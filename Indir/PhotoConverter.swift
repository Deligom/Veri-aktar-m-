import Foundation
import AVFoundation
import CoreMedia

/// Fotoğraflar'ın kabul etmediği videoyu kabul edeceği hâle getirir. Üç yol, ucuzdan pahalıya:
/// 1. `retag`: HEVC videonun "hev1" etiketini Apple'ın beklediği "hvc1" yapar (görüntüye dokunmaz, saniyeler sürer).
/// 2. `repack`: görüntü ve sesi olduğu gibi yeni bir MP4'e koyar (kalite kaybı yok, hızlı).
/// 3. `reencode`: videoyu baştan kodlar (uzun sürer, uygulama açık kalmalı).
enum PhotoConverter {
    enum Failure: LocalizedError {
        case interrupted            // uygulama arka plana geçti: açılınca yeniden denenir
        case reason(String)
        var errorDescription: String? {
            switch self {
            case .interrupted: return "Çevirme yarıda kaldı"
            case .reason(let s): return s
            }
        }
    }

    // MARK: 1. Etiket

    /// "hev1" → "hvc1". Videoda bu etiket yoksa nil döner.
    static func retag(_ url: URL, to out: URL) throws -> Bool {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let size = try file.seekToEnd()
        var pos: UInt64 = 0
        var found: [UInt64] = []
        while pos + 8 <= size {
            try file.seek(toOffset: pos)
            guard let head = try file.read(upToCount: 16), head.count >= 8 else { break }
            let b = [UInt8](head)
            var length = b[0..<4].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            if length == 1, b.count == 16 { length = b[8..<16].reduce(UInt64(0)) { $0 << 8 | UInt64($1) } }
            if length == 0 { length = size - pos }
            guard length >= 8, pos + length <= size else { break }
            if Array(b[4..<8]) == Array("moov".utf8), length < 200_000_000 {
                try file.seek(toOffset: pos)
                let moov = try file.read(upToCount: Int(length)) ?? Data()
                var from = moov.startIndex
                // Etiket yalnızca "stsd" kutusunun içindeyse değiştirilir.
                while let stsd = moov.range(of: Data("stsd".utf8), in: from..<moov.endIndex) {
                    let end = min(stsd.upperBound + 64, moov.endIndex)
                    if let tag = moov.range(of: Data("hev1".utf8), in: stsd.upperBound..<end) {
                        found.append(pos + UInt64(tag.lowerBound - moov.startIndex))
                    }
                    from = stsd.upperBound
                }
            }
            pos += length
        }
        guard !found.isEmpty else { return false }
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.copyItem(at: url, to: out)
        let target = try FileHandle(forWritingTo: out)
        defer { try? target.close() }
        for offset in found {
            try target.seek(toOffset: offset)
            try target.write(contentsOf: Data("hvc1".utf8))
        }
        return true
    }

    // MARK: 2. Yeniden paketleme

    static func repack(_ url: URL, to out: URL) async throws {
        try? FileManager.default.removeItem(at: out)
        guard let session = AVAssetExportSession(asset: AVURLAsset(url: url), presetName: AVAssetExportPresetPassthrough),
              session.supportedFileTypes.contains(.mp4) else { throw Failure.reason("yeniden paketlenemiyor") }
        session.outputURL = out
        session.outputFileType = .mp4
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously { c.resume() }
        }
        guard session.status == .completed else { throw mapped(session.error) }
        try await checkLength(of: out, against: url)
    }

    // MARK: 3. Yeniden kodlama

    /// iPhone'da VP9 ve AV1 çözücüsü vardır ama uygulamalara kapalı gelir; varsa bu çağrı açar, yoksa hiçbir şey yapmaz.
    private static let openDecoders: Void = {
        typealias Register = @convention(c) (CMVideoCodecType) -> Void
        guard let library = dlopen("/System/Library/Frameworks/VideoToolbox.framework/VideoToolbox", RTLD_NOW),
              let symbol = dlsym(library, "VTRegisterSupplementalVideoDecoderIfAvailable") else { return }
        let register = unsafeBitCast(symbol, to: Register.self)
        register(0x76703039)   // 'vp09'
        register(0x61763031)   // 'av01'
    }()

    static func reencode(_ url: URL, to out: URL, progress: @escaping (Double) -> Void) async throws {
        _ = openDecoders
        try? FileManager.default.removeItem(at: out)
        let asset = AVURLAsset(url: url)
        guard let video = try? await asset.loadTracks(withMediaType: .video).first else {
            throw Failure.reason("iPhone bu dosyadaki görüntüyü okuyamıyor")
        }
        let (size, transform, fps, rate) = try await video.load(.naturalSize, .preferredTransform, .nominalFrameRate, .estimatedDataRate)
        let duration = CMTimeGetSeconds(try await asset.load(.duration))
        guard size.width >= 2, size.height >= 2, duration > 0 else { throw Failure.reason("videonun boyutu okunamadı") }

        let reader = try AVAssetReader(asset: asset)
        let videoOut = AVAssetReaderTrackOutput(track: video, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ])
        videoOut.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOut) else { throw Failure.reason("iPhone bu videonun görüntüsünü çözemiyor") }
        reader.add(videoOut)

        let writer = try AVAssetWriter(outputURL: out, fileType: .mp4)
        let width = Int(size.width) / 2 * 2, height = Int(size.height) / 2 * 2
        // Boyut şişmesin: kaynağın bit hızının biraz üstü, çözünürlüğe göre bir alt sınırla.
        let floor = Double(width * height) * Double(fps > 0 ? fps : 30) * 0.013
        let bitrate = Int(min(max(Double(rate) * 1.3, floor, 300_000), 14_000_000))
        let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitrate]
        ])
        videoIn.transform = transform
        videoIn.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoIn) else { throw Failure.reason("video kodlayıcı açılamadı") }
        writer.add(videoIn)

        var sound: (input: AVAssetWriterInput, output: AVAssetReaderOutput)?
        let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        if let track = audioTracks.first {
            let output = AVAssetReaderAudioMixOutput(audioTracks: [track], audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ])
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 128_000
            ])
            input.expectsMediaDataInRealTime = false
            // Sessiz bir kopya vermektense hata söylenir.
            guard reader.canAdd(output), writer.canAdd(input) else { throw Failure.reason("videonun sesi çözülemiyor") }
            reader.add(output)
            writer.add(input)
            sound = (input, output)
        }

        guard reader.startReading() else { throw mapped(reader.error) }
        guard writer.startWriting() else { reader.cancelReading(); throw mapped(writer.error) }
        writer.startSession(atSourceTime: .zero)

        await withTaskCancellationHandler {
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    await pump(videoOut, into: videoIn, writer: writer, label: "indir.video") { progress(min(1, $0 / duration)) }
                }
                if let sound {
                    group.addTask { await pump(sound.output, into: sound.input, writer: writer, label: "indir.ses", tick: nil) }
                }
            }
        } onCancel: {
            reader.cancelReading()
        }

        if Task.isCancelled || reader.status == .cancelled {
            writer.cancelWriting()
            throw CancellationError()
        }
        if reader.status == .failed {
            writer.cancelWriting()
            throw mapped(reader.error)
        }
        if writer.status == .writing { await writer.finishWriting() }
        guard writer.status == .completed else { throw mapped(writer.error) }
        try await checkLength(of: out, against: url)
    }

    /// Okunan örnekleri yazıcıya taşır; örnek bitince ya da yazıcı durunca döner.
    private static func pump(_ output: AVAssetReaderOutput, into input: AVAssetWriterInput, writer: AVAssetWriter,
                             label: String, tick: ((Double) -> Void)?) async {
        let queue = DispatchQueue(label: label)
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            var finished = false
            var ticks = 0
            func end(_ mark: Bool) {
                guard !finished else { return }
                finished = true
                if mark { input.markAsFinished() }
                c.resume()
            }
            input.requestMediaDataWhenReady(on: queue) {
                while !finished, input.isReadyForMoreMediaData {
                    guard writer.status == .writing, let sample = output.copyNextSampleBuffer(), input.append(sample) else {
                        end(writer.status == .writing)
                        return
                    }
                    ticks += 1
                    if ticks % 30 == 0, let tick { tick(CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))) }
                }
            }
            // Yazıcı bozulursa yukarıdaki blok bir daha çağrılmaz: saniyede bir bakılır ki iş asılı kalmasın.
            func watch() {
                queue.asyncAfter(deadline: .now() + 1) {
                    guard !finished else { return }
                    if writer.status != .writing { end(false) } else { watch() }
                }
            }
            watch()
        }
    }

    // MARK: Yardımcılar

    /// Çevrilen dosya asıl video kadar uzun mu. Asıl video kayıttan sonra silinebildiği için yarım kopya kabul edilmez.
    private static func checkLength(of out: URL, against source: URL) async throws {
        let a = CMTimeGetSeconds(try await AVURLAsset(url: out).load(.duration))
        let b = CMTimeGetSeconds(try await AVURLAsset(url: source).load(.duration))
        guard a.isFinite, b.isFinite, a >= b - max(2, b * 0.01) else { throw Failure.reason("çevrilen video eksik çıktı") }
    }

    private static func mapped(_ error: Error?) -> Error {
        guard let e = error as NSError? else { return Failure.reason("bilinmeyen hata") }
        if e.domain == AVFoundationErrorDomain {
            // -11847: uygulama arka plana geçti, -11819: ses/görüntü hizmeti yeniden başladı, -11846: oturum kesildi
            if [-11847, -11819, -11846].contains(e.code) { return Failure.interrupted }
            if e.code == AVError.Code.diskFull.rawValue { return Failure.reason("telefonda yer kalmadı") }
            let undecodable: [AVError.Code] = [.decoderNotFound, .decoderTemporarilyUnavailable, .fileFormatNotRecognized, .decodeFailed]
            if undecodable.contains(where: { $0.rawValue == e.code }) { return Failure.reason("iPhone bu biçimi çözemiyor (\(e.code))") }
        }
        return Failure.reason("\(e.localizedDescription) (\(e.code))")
    }

    /// Videonun biçimi, kullanıcıya söylemek için ("AV1", "VP9", "WEBM"…).
    static func format(of url: URL) async -> String {
        let ext = url.pathExtension.uppercased()
        guard let track = try? await AVURLAsset(url: url).loadTracks(withMediaType: .video).first,
              let description = try? await track.load(.formatDescriptions).first else { return ext }
        let code = CMFormatDescriptionGetMediaSubType(description)
        let tag = String(bytes: [24, 16, 8, 0].map { UInt8(code >> $0 & 0xFF) }, encoding: .ascii) ?? ""
        let names = ["avc1": "H.264", "avc3": "H.264", "hvc1": "HEVC", "hev1": "HEVC", "dvh1": "Dolby Vision",
                     "vp09": "VP9", "vp08": "VP8", "av01": "AV1", "mp4v": "MPEG-4"]
        return names[tag] ?? (tag.isEmpty ? ext : tag)
    }
}
