import SwiftUI
import AVFoundation
import Photos
import ImageIO
import UniformTypeIdentifiers
import UIKit
import PhotosUI
import AVKit
import CoreMotion
import Vision
import CoreImage
import CoreImage.CIFilterBuiltins

final class PortraitDelegate: NSObject, UIApplicationDelegate { func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask { .portrait } }
@main struct DualCamApp: App { @UIApplicationDelegateAdaptor(PortraitDelegate.self) var delegate; var body: some Scene { WindowGroup { CameraView() } } }
final class Camera: NSObject, ObservableObject, AVCapturePhotoCaptureDelegate, AVCaptureFileOutputRecordingDelegate {
    let session = AVCaptureSession()
    let queue = DispatchQueue(label: "camera.session")
    let photo = AVCapturePhotoOutput()
    let movie = AVCaptureMovieFileOutput()
    private var input: AVCaptureDeviceInput?
    // Access below is serialized on the session queue.
    private var wantsSession = false
    private var askingForAccess = false
    private var configured = false
    private var burstGeneration = 0
    private var needsPreviewCheck = false
    @Published private(set) var previewRecoveryRequest = 0
    @Published var lens = 0.5
    @Published var front = false
    @Published var iso = 100.0
    @Published var shutterSeconds = 1.0/60
    @Published var temperature = 5500.0
    @Published var panoCount = 0
    @Published var panoActive = false
    private var panoFrames: [UIImage] = []
    private var collecting = false
    private var panoBusy = false
    func manualExposure(_ iso: Double, _ seconds: Double) { queue.async {
        guard let d = self.input?.device, d.isExposureModeSupported(.custom) else { self.report("Không hỗ trợ chỉnh tay phơi sáng"); return }
        do { try d.lockForConfiguration(); defer { d.unlockForConfiguration() }
            let i = min(max(Float(iso),d.activeFormat.minISO),d.activeFormat.maxISO)
            let t = min(max(seconds,CMTimeGetSeconds(d.activeFormat.minExposureDuration)),CMTimeGetSeconds(d.activeFormat.maxExposureDuration))
            d.setExposureModeCustom(duration: CMTime(seconds:t,preferredTimescale:1000000),iso:i,completionHandler:nil)
            DispatchQueue.main.async { self.iso = Double(i); self.shutterSeconds = t }
        } catch { self.report(error.localizedDescription) }
    } }
    func whiteBalance(_ kelvin: Double) { queue.async {
        guard let d = self.input?.device, d.isWhiteBalanceModeSupported(.locked) else { self.report("Không hỗ trợ cân bằng trắng tay"); return }
        do { try d.lockForConfiguration(); defer { d.unlockForConfiguration() }
            var g = d.deviceWhiteBalanceGains(for: AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature:Float(kelvin),tint:0))
            g.redGain = min(max(g.redGain,1),d.maxWhiteBalanceGain); g.greenGain = min(max(g.greenGain,1),d.maxWhiteBalanceGain); g.blueGain = min(max(g.blueGain,1),d.maxWhiteBalanceGain)
            d.setWhiteBalanceModeLocked(with:g,completionHandler:nil)
            DispatchQueue.main.async { self.temperature = kelvin }
        } catch { self.report(error.localizedDescription) }
    } }
    func manualFocus(_ value: Double) { queue.async { guard let d = self.input?.device, d.isLockingFocusWithCustomLensPositionSupported else { self.report("Ống kính không hỗ trợ lấy nét tay"); return }; do { try d.lockForConfiguration(); defer { d.unlockForConfiguration() }; d.setFocusModeLocked(lensPosition:Float(value),completionHandler:nil) } catch { self.report(error.localizedDescription) } } }
    func autoControls() { queue.async { guard let d = self.input?.device else { return }; do { try d.lockForConfiguration(); defer { d.unlockForConfiguration() }; if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }; if d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { d.whiteBalanceMode = .continuousAutoWhiteBalance }; if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }; DispatchQueue.main.async { self.locked = false } } catch { self.report(error.localizedDescription) } } }
    func beginPano() { queue.async { self.panoFrames = []; self.collecting = true; self.panoBusy = false; DispatchQueue.main.async { self.panoCount = 0; self.panoActive = true }; self.report("Chụp từng ảnh, dịch máy sang phải khoảng 1/3 khung") } }
    func finishPano() { queue.async {
        guard !self.panoBusy else { self.report("Chờ ảnh xử lý xong"); return }
        let frames = self.panoFrames; self.collecting = false; self.panoFrames = []
        DispatchQueue.main.async { self.panoActive = false; self.panoCount = 0 }
        guard frames.count >= 2 else { self.report("Cần ít nhất 2 ảnh"); return }
        DispatchQueue.global(qos:.userInitiated).async {
            guard let image = self.stitch(frames), let data = image.jpegData(compressionQuality:0.95) else { self.report("Không ghép được: cần ảnh chồng lấp rõ"); return }
            DispatchQueue.main.async { self.thumbnail = image }
            PHPhotoLibrary.requestAuthorization(for:.addOnly) { status in
                guard status == .authorized || status == .limited else { self.report("Cần quyền lưu ảnh"); return }
                PHPhotoLibrary.shared().performChanges({ PHAssetCreationRequest.forAsset().addResource(with:.photo,data:data,options:nil) }) { ok,err in self.report(ok ? "Đã lưu Panorama" : (err?.localizedDescription ?? "Lỗi lưu")) }
            }
        }
    } }
    private func stitch(_ frames: [UIImage]) -> UIImage? {
        guard let first = frames.first else { return nil }
        var positions = [CGPoint.zero]
        for i in 1..<frames.count {
            guard let a = frames[i-1].cgImage, let b = frames[i].cgImage else { return nil }
            let request = VNTranslationalImageRegistrationRequest(targetedCGImage:a)
            do { try VNImageRequestHandler(cgImage:b).perform([request]) } catch { return nil }
            guard let transform = request.results?.first?.alignmentTransform else { return nil }
            let dx = transform.tx, dy = -transform.ty
            guard abs(dx) > 10, abs(dx) < first.size.width*0.85, abs(dy) < first.size.height*0.25 else { return nil }
            let p = positions[i-1]; positions.append(CGPoint(x:p.x+dx,y:p.y+dy))
        }
        let minX = positions.map{$0.x}.min() ?? 0, minY = positions.map{$0.y}.min() ?? 0
        let maxX = zip(positions,frames).map{$0.0.x+$0.1.size.width}.max() ?? 0
        let maxY = zip(positions,frames).map{$0.0.y+$0.1.size.height}.max() ?? 0
        let width = maxX-minX, height = maxY-minY
        guard width > 0, height > 0, width*height < 40000000 else { return nil }
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        return UIGraphicsImageRenderer(size:CGSize(width:width,height:height),format:format).image { ctx in
            UIColor.black.setFill(); ctx.fill(CGRect(x:0,y:0,width:width,height:height))
            for (p,img) in zip(positions,frames) { img.draw(at:CGPoint(x:p.x-minX,y:p.y-minY)) }
        }
    }
    private var rearLens = 0.5
    func flip() { queue.async { guard !self.movie.isRecording else { return }; self.changeLens(self.input?.device.position == .front ? self.rearLens : 1.0) } }
    @Published var zoom = 1.0
    @Published var maximum = 1.0
    @Published var recording = false
    @Published var message = ""
    @Published var ready = false
    @Published var exposure = 0.0
    @Published var torch = false
    @Published var locked = false
    @Published var resolution = "1080p"
    @Published var fps = 30
    @Published var thumbnail: UIImage?
    @Published private(set) var previewAspect: CGFloat = 3.0/4
    private func refreshPreviewAspect(_ device: AVCaptureDevice) {
        let d = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        guard d.width > 0, d.height > 0 else { return }
        let a = CGFloat(min(d.width,d.height)) / CGFloat(max(d.width,d.height))
        DispatchQueue.main.async { self.previewAspect = a }
    }
    func configureVideo(_ resolution: String, _ fps: Int) { queue.async {
        guard !self.movie.isRecording, let d = self.input?.device else { return }
        let width: Int32 = resolution == "4K" ? 3840 : (resolution == "720p" ? 1280 : 1920)
        let height: Int32 = resolution == "4K" ? 2160 : (resolution == "720p" ? 720 : 1080)
        guard let format = d.formats.first(where: { f in
            let size = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            return size.width == width && size.height == height && f.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= Double(fps) && $0.maxFrameRate >= Double(fps) }
        }) else { self.report("Ống kính không hỗ trợ cấu hình này"); return }
        do { self.session.beginConfiguration(); defer { self.session.commitConfiguration() }; try d.lockForConfiguration(); defer { d.unlockForConfiguration() }; d.activeFormat = format; self.refreshPreviewAspect(d); d.activeVideoMinFrameDuration = CMTime(value: 1, timescale: Int32(fps)); d.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: Int32(fps)); DispatchQueue.main.async { self.resolution = resolution; self.fps = fps } } catch { self.report(error.localizedDescription) }
    } }
    func setExposure(_ value: Double) { queue.async { guard let d = self.input?.device else { return }; do { try d.lockForConfiguration(); let v = min(max(Float(value), d.minExposureTargetBias), d.maxExposureTargetBias); d.setExposureTargetBias(v, completionHandler: nil); d.unlockForConfiguration(); DispatchQueue.main.async { self.exposure = Double(v) } } catch { self.report(error.localizedDescription) } } }
    func toggleTorch() { queue.async { guard let d = self.input?.device, d.hasTorch, d.isTorchAvailable else { self.report("Không hỗ trợ đèn"); return }; do { try d.lockForConfiguration(); d.torchMode = d.torchMode == .on ? .off : .on; let on = d.torchMode == .on; d.unlockForConfiguration(); DispatchQueue.main.async { self.torch = on } } catch { self.report(error.localizedDescription) } } }
    func toggleLock() { queue.async { guard let d = self.input?.device else { return }; do { try d.lockForConfiguration(); let lock = d.exposureMode != .locked; let e: AVCaptureDevice.ExposureMode = lock ? .locked : .continuousAutoExposure; let f: AVCaptureDevice.FocusMode = lock ? .locked : .continuousAutoFocus; if d.isExposureModeSupported(e) { d.exposureMode = e }; if d.isFocusModeSupported(f) { d.focusMode = f }; d.unlockForConfiguration(); DispatchQueue.main.async { self.locked = lock } } catch { self.report(error.localizedDescription) } } }
    func report(_ text: String) { DispatchQueue.main.async { self.message = text } }
    func setForeground(_ active: Bool) {
        queue.async {
            self.wantsSession = active
            if active {
                self.prepareOrResume()
            } else {
                self.burstGeneration += 1
                self.needsPreviewCheck = true
                DispatchQueue.main.async { self.ready = false }
                if self.movie.isRecording { self.movie.stopRecording() }
                // Let iOS interrupt and resume capture; don't force a cold restart.
            }
        }
    }

    private func prepareOrResume() {
        guard wantsSession else { return }
        if configured {
            resumeSession()
            return
        }
        guard !askingForAccess else { return }
        askingForAccess = true
        AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
            guard let self else { return }
            guard granted else {
                self.queue.async {
                    self.askingForAccess = false
                    self.report("Cần cấp quyền camera")
                }
                return
            }
            AVCaptureDevice.requestAccess(for: .audio) { audio in
                self.queue.async {
                    self.askingForAccess = false
                    self.session.beginConfiguration()
                    self.session.sessionPreset = .high
                    if self.session.canAddOutput(self.photo) { self.session.addOutput(self.photo) }
                    if self.session.canAddOutput(self.movie) { self.session.addOutput(self.movie) }
                    if audio, let mic = AVCaptureDevice.default(for: .audio), let i = try? AVCaptureDeviceInput(device: mic), self.session.canAddInput(i) { self.session.addInput(i) }
                    self.session.commitConfiguration()
                    self.configured = true
                    self.resumeSession()
                }
            }
        }
    }

    func recoverSession(checkPreview: Bool = false) {
        queue.async {
            if checkPreview { self.needsPreviewCheck = true }
            self.resumeSession()
        }
    }

    private func resumeSession() {
        guard wantsSession, configured, !session.isInterrupted else { return }
        if input == nil {
            // Keep the broken physical rear 1x out of the capture graph.
            changeLens(0.5)
            applyZoom(2)
        }
        guard input != nil else { return }
        if !session.isRunning { session.startRunning() }
        guard session.isRunning, !session.isInterrupted else { return }
        let checkPreview = needsPreviewCheck
        needsPreviewCheck = false
        DispatchQueue.main.async {
            self.ready = true
            if checkPreview { self.previewRecoveryRequest += 1 }
        }
    }

    private func changeLens(_ value: Double) {
        guard !movie.isRecording, let device = AVCaptureDevice.default(value == 1.0 ? .builtInWideAngleCamera : (value == 0.5 ? .builtInUltraWideCamera : .builtInTelephotoCamera), for: .video, position: value == 1.0 ? .front : .back), let next = try? AVCaptureDeviceInput(device: device) else { report("Không mở được ống kính"); return }
        session.beginConfiguration()
        let old = input
        if let old { session.removeInput(old) }
        if session.canAddInput(next) { session.addInput(next); input = next } else { if let old, session.canAddInput(old) { session.addInput(old) }; session.commitConfiguration(); report("Không chuyển được camera"); return }
        session.commitConfiguration()
        refreshPreviewAspect(device)
        do { try device.lockForConfiguration(); device.videoZoomFactor = 1; device.unlockForConfiguration() } catch { report(error.localizedDescription) }
        if value != 1.0 { rearLens = value }
        let maxZoom = Double(min(device.maxAvailableVideoZoomFactor, 8))
        DispatchQueue.main.async { self.front = value == 1.0; self.lens = value; self.zoom = 1; self.maximum = maxZoom; self.locked = false; self.torch = false; self.exposure = 0 }
    }
    func select(_ value: Double) { queue.async { self.changeLens(value) } }
    func absoluteZoom(_ value: Double) { queue.async {
        guard let current = self.input?.device else { return }
        let auto = UserDefaults.standard.object(forKey:"autoLens") == nil || UserDefaults.standard.bool(forKey:"autoLens")
        var lens = current.position == .front ? 1.0 : self.rearLens
        if auto && current.position == .back && !self.movie.isRecording && !self.collecting {
            let target = value >= 3 ? 3.0 : 0.5
            if target != lens { self.changeLens(target); lens = self.rearLens }
        }
        self.applyZoom(value/lens)
    } }
    func setZoom(_ value:Double) { queue.async { self.applyZoom(value) } }
    private func applyZoom(_ value:Double) { guard let d = input?.device else { return }; do { try d.lockForConfiguration(); let z = min(max(CGFloat(value),1),min(d.maxAvailableVideoZoomFactor,8)); d.videoZoomFactor = z; d.unlockForConfiguration(); DispatchQueue.main.async { self.zoom = Double(z) } } catch { report(error.localizedDescription) } }
    func focus(_ point: CGPoint) { queue.async { guard let d = self.input?.device else { return }; do { try d.lockForConfiguration(); defer { d.unlockForConfiguration() }; DispatchQueue.main.async { self.locked = false }; if d.isFocusPointOfInterestSupported && d.isFocusModeSupported(.autoFocus) { d.focusPointOfInterest = point; d.focusMode = .autoFocus }; if d.isExposurePointOfInterestSupported && d.isExposureModeSupported(.continuousAutoExposure) { d.exposurePointOfInterest = point; d.exposureMode = .continuousAutoExposure } } catch { self.report(error.localizedDescription) } } }
    func burst(ratio: String) {
        queue.async {
            guard self.wantsSession, self.session.isRunning, !self.session.isInterrupted else { return }
            let generation = self.burstGeneration
            for i in 0..<5 {
                self.queue.asyncAfter(deadline: .now() + Double(i) * 0.65) {
                    self.captureOnQueue(ratio: ratio, burst: generation)
                }
            }
        }
    }
    func capture(ratio: String) { queue.async { self.captureOnQueue(ratio: ratio) } }
    private func captureOnQueue(ratio: String, burst: Int? = nil) {
        guard wantsSession, session.isRunning, !session.isInterrupted,
              burst == nil || burst == burstGeneration,
              input != nil, photo.connection(with: .video)?.isActive == true else { return }
        if self.collecting { guard !self.panoBusy, self.panoFrames.count < 12 else { return }; self.panoBusy = true }
        let prefs = UserDefaults.standard; let heic = prefs.string(forKey: "format") == "HEIC"; let codec: AVVideoCodecType = heic && self.photo.availablePhotoCodecTypes.contains(.hevc) ? .hevc : .jpeg; let raw = prefs.string(forKey:"format") == "RAW" && !self.collecting && !self.movie.isRecording; let s: AVCapturePhotoSettings; if raw, let pixel = self.photo.availableRawPhotoPixelFormatTypes.first { s = AVCapturePhotoSettings(rawPixelFormatType:pixel) } else { if raw { self.report("RAW không hỗ trợ, lưu JPEG") }; s = AVCapturePhotoSettings(format:[AVVideoCodecKey:codec]) }; let q: AVCapturePhotoOutput.QualityPrioritization = prefs.string(forKey: "quality") == "Nhanh" ? .speed : .quality; s.photoQualityPrioritization = q.rawValue <= self.photo.maxPhotoQualityPrioritization.rawValue ? q : self.photo.maxPhotoQualityPrioritization; if let c = self.photo.connection(with:.video), c.isVideoOrientationSupported { c.videoOrientation = self.captureOrientation }
        self.captureLock.lock(); self.captureInfo[s.uniqueID] = (self.captureOrientation,ratio); self.captureLock.unlock()
        self.photo.capturePhoto(with: s, delegate: self)
    }
    private let captureLock = NSLock()
    private var captureInfo: [Int64:(AVCaptureVideoOrientation,String)] = [:]
    var captureOrientation: AVCaptureVideoOrientation = .portrait
    func orient(_ value: AVCaptureVideoOrientation) { queue.async { self.captureOrientation = value } }
    var playbackRate = 1.0
    func video() { queue.async { if self.movie.isRecording { self.movie.stopRecording(); if UserDefaults.standard.bool(forKey:"lockWBVideo"), let d = self.input?.device, d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { if (try? d.lockForConfiguration()) != nil { d.whiteBalanceMode = .continuousAutoWhiteBalance; d.unlockForConfiguration() } }; return }; guard self.wantsSession, self.session.isRunning, !self.session.isInterrupted, self.input != nil, self.movie.connection(with: .video)?.isActive == true else { return }; let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov"); if let connection = self.movie.connection(with:.video) { if connection.isVideoOrientationSupported { connection.videoOrientation = self.captureOrientation }; if connection.isVideoStabilizationSupported { connection.preferredVideoStabilizationMode = UserDefaults.standard.object(forKey:"stabilize") == nil || UserDefaults.standard.bool(forKey:"stabilize") ? .auto : .off }; let codec: AVVideoCodecType = UserDefaults.standard.string(forKey:"codec") == "H.264" ? .h264 : .hevc; if self.movie.availableVideoCodecTypes.contains(codec) { var settings:[String:Any] = [AVVideoCodecKey:codec]; let bitrate = UserDefaults.standard.integer(forKey:"videoBitrate"); if bitrate > 0 && self.movie.supportedOutputSettingsKeys(for:connection).contains(AVVideoCompressionPropertiesKey) { settings[AVVideoCompressionPropertiesKey] = [AVVideoAverageBitRateKey:bitrate*1_000_000] }; self.movie.setOutputSettings(settings,for:connection) } }; if UserDefaults.standard.bool(forKey:"lockWBVideo"), let d = self.input?.device, d.isWhiteBalanceModeSupported(.locked) { if (try? d.lockForConfiguration()) != nil { d.whiteBalanceMode = .locked; d.unlockForConfiguration() } }; self.movie.startRecording(to: url, recordingDelegate: self); DispatchQueue.main.async { self.recording = true } } }
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto p: AVCapturePhoto, error: Error?) { captureLock.lock(); let info = captureInfo.removeValue(forKey:p.resolvedSettings.uniqueID); captureLock.unlock(); guard let original = p.fileDataRepresentation(), error == nil else { queue.async { self.panoBusy = false }; report(error?.localizedDescription ?? "Lỗi ảnh"); return }; guard let info else { report("Thiếu thông tin khung ảnh"); return }; if collecting {
        if let image = UIImage(data:original) { let scale = min(1,1600/max(image.size.width,image.size.height)); let size = CGSize(width:image.size.width*scale,height:image.size.height*scale); let fmt = UIGraphicsImageRendererFormat(); fmt.scale = 1; let normalized = UIGraphicsImageRenderer(size:size,format:fmt).image { _ in image.draw(in:CGRect(origin:.zero,size:size)) }; queue.async { self.panoFrames.append(normalized); self.panoBusy = false; let count = self.panoFrames.count; DispatchQueue.main.async { self.panoCount = count } } } else { queue.async { self.panoBusy = false } }; return
        }
        let data: Data
        if p.isRawPhoto {
            data = original
        } else if let processed = processPhoto(original, orientation: info.0, ratio: info.1) {
            data = processed
        } else {
            report("Không thể xuất đúng tỷ lệ, chưa lưu ảnh")
            return
        }
        DispatchQueue.main.async { self.thumbnail = UIImage(data: data) }; PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in guard status == .authorized || status == .limited else { self.report("Cần quyền lưu ảnh"); return }; PHPhotoLibrary.shared().performChanges({ PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil) }) { ok, err in self.report(ok ? "Đã lưu ảnh" : (err?.localizedDescription ?? "Lỗi lưu ảnh")) } } }
    func processPhoto(_ data: Data, orientation: AVCaptureVideoOrientation, ratio: String) -> Data? {
        let prefs = UserDefaults.standard
        let limit = prefs.integer(forKey: "pixels")
        let effect = prefs.string(forKey:"effect") ?? "Gốc"
        let stamp = prefs.bool(forKey:"stamp")
        let enhance = prefs.bool(forKey:"enhance")
        guard var image = UIImage(data: data) else { return nil }
        let normalizedFormat = UIGraphicsImageRendererFormat(); normalizedFormat.scale = 1
        let originalSize = CGSize(width:image.size.width*image.scale,height:image.size.height*image.scale)
        image = UIGraphicsImageRenderer(size:originalSize,format:normalizedFormat).image { _ in image.draw(in:CGRect(origin:.zero,size:originalSize)) }
        if let input = CIImage(image:image) { var result = input; if enhance { result = result.applyingFilter("CIHighlightShadowAdjust",parameters:["inputShadowAmount":0.55,"inputHighlightAmount":0.8]) }; let name = effect == "Film" ? "CIPhotoEffectInstant" : effect == "B&W" ? "CIPhotoEffectMono" : effect == "Vintage" ? "CIPhotoEffectTransfer" : effect == "Cinematic" ? "CIPhotoEffectProcess" : ""; if !name.isEmpty { result = result.applyingFilter(name) }; if let cg = CIContext().createCGImage(result,from:result.extent) { image = UIImage(cgImage:cg) } }
        let size = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        let landscape = orientation == .landscapeLeft || orientation == .landscapeRight
        // Use integer multiples of the selected aspect, even after resizing.
        let unit = photoUnits(ratio, landscape: landscape)
        guard let target = photoTarget(size, unit: unit, limit: limit) else { return nil }
        let scale = max(target.width / size.width, target.height / size.height)
        let drawRect = CGRect(x: (target.width - size.width * scale)/2,
                              y: (target.height - size.height * scale)/2,
                              width: size.width * scale, height: size.height * scale)
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        let rendered = UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: drawRect)
            if stamp { let label = DateFormatter.localizedString(from:Date(),dateStyle:.short,timeStyle:.short) as NSString; let attrs:[NSAttributedString.Key:Any] = [.font:UIFont.monospacedDigitSystemFont(ofSize:max(12,target.width*0.025),weight:.semibold),.foregroundColor:UIColor.white,.backgroundColor:UIColor.black.withAlphaComponent(0.6)]; let bounds = label.size(withAttributes:attrs); label.draw(at:CGPoint(x:max(0,target.width-bounds.width-12),y:max(0,target.height-bounds.height-12)),withAttributes:attrs) } }
        guard let cg = rendered.cgImage else { return nil }
        let output = NSMutableData()
        let type = prefs.string(forKey: "format") == "HEIC" ? UTType.heic.identifier : UTType.jpeg.identifier
        guard let dest = CGImageDestinationCreateWithData(output as CFMutableData, type as CFString, 1, nil) else {
            return rendered.jpegData(compressionQuality: 0.95)
        }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
        if CGImageDestinationFinalize(dest) { return output as Data }
        return rendered.jpegData(compressionQuality: 0.95)
    }
    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo url: URL, from connections: [AVCaptureConnection], error: Error?) {
        DispatchQueue.main.async { self.recording = false }
        if let error { report(error.localizedDescription); return }
        let rate = playbackRate
        if rate == 1 { saveVideo(url); return }
        report("Đang xử lý video...")
        Task {
            do {
                let asset = AVURLAsset(url:url)
                let duration = try await asset.load(.duration)
                guard let source = try await asset.loadTracks(withMediaType:.video).first else { self.saveVideo(url); return }
                let composition = AVMutableComposition()
                guard let track = composition.addMutableTrack(withMediaType:.video,preferredTrackID:kCMPersistentTrackID_Invalid) else { self.saveVideo(url); return }
                let range = CMTimeRange(start:.zero,duration:duration)
                try track.insertTimeRange(range,of:source,at:.zero)
                track.preferredTransform = try await source.load(.preferredTransform)
                track.scaleTimeRange(range,toDuration:CMTimeMultiplyByFloat64(duration,multiplier:1/rate))
                guard let exporter = AVAssetExportSession(asset:composition,presetName:AVAssetExportPresetHighestQuality) else { self.saveVideo(url); return }
                let dest = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".mov")
                exporter.outputURL = dest; exporter.outputFileType = .mov
                await exporter.export()
                if exporter.status == .completed { try? FileManager.default.removeItem(at:url); self.saveVideo(dest) } else { self.saveVideo(url) }
            } catch { self.report(error.localizedDescription); self.saveVideo(url) }
        }
    }
    func saveVideo(_ url:URL) { PHPhotoLibrary.requestAuthorization(for:.addOnly) { status in
        guard status == .authorized || status == .limited else { self.report("Cần quyền lưu video"); return }
        PHPhotoLibrary.shared().performChanges({ PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL:url) }) { ok,err in if ok { try? FileManager.default.removeItem(at:url) }; self.report(ok ? "Đã lưu video" : (err?.localizedDescription ?? "Lỗi lưu video")) }
    } }
}

struct Preview: UIViewRepresentable {
    let camera: Camera
    let orientation: AVCaptureVideoOrientation
    let recoveryRequest: Int
    class Surface: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
        var camera: Camera?
        var lastRecoveryRequest = 0
        var orientation: AVCaptureVideoOrientation = .portrait

        func applyPreviewOrientation() {
            if let connection = preview.connection, connection.isVideoOrientationSupported {
                connection.videoOrientation = orientation
            }
        }

        func recoverPreviewIfNeeded(_ request: Int) {
            guard request != lastRecoveryRequest else { return }
            lastRecoveryRequest = request
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self, self.lastRecoveryRequest == request,
                      self.window != nil, UIApplication.shared.applicationState == .active,
                      let session = self.preview.session, session.isRunning, !session.isInterrupted,
                      !self.preview.isPreviewing else { return }
                // Recover only the preview connection; keep the capture session and lens.
                self.preview.session = nil
                self.preview.session = session
                self.applyPreviewOrientation()
            }
        }

        let target = UIView()
        let sun = UILabel()
        let exposureTrack = UIView()
        let evLabel = UILabel()
        var initialEV = 0.0
        var token = 0
        func mark(_ point:CGPoint) {
            target.frame = CGRect(x:point.x-32,y:point.y-32,width:64,height:64)
            target.layer.borderColor = UIColor.systemYellow.cgColor; target.layer.borderWidth = 1.5
            target.isUserInteractionEnabled = false; target.isHidden = false
            sun.frame = CGRect(x:min(bounds.width-38,point.x+36),y:max(0,min(bounds.height-140,point.y-70)),width:38,height:140)
            exposureTrack.frame = CGRect(x:sun.frame.midX-0.5,y:sun.frame.minY+5,width:1,height:130); exposureTrack.backgroundColor = .systemYellow; exposureTrack.isHidden = false; exposureTrack.isUserInteractionEnabled = false
            sun.text = "☀"; sun.textColor = .systemYellow; sun.textAlignment = .center; sun.isHidden = false
            token += 1; let t = token
            DispatchQueue.main.asyncAfter(deadline:.now()+4) { [weak self] in guard let self, self.token == t, self.camera?.locked != true else { return }; self.target.isHidden = true; self.sun.isHidden = true; self.exposureTrack.isHidden = true; self.evLabel.isHidden = true }
        }
        @objc func tap(_ g:UITapGestureRecognizer) { let p = g.location(in:self); camera?.focus(preview.captureDevicePointConverted(fromLayerPoint:p)); mark(p) }
        @objc func hold(_ g:UILongPressGestureRecognizer) { if g.state == .began { let p = g.location(in:self); camera?.focus(preview.captureDevicePointConverted(fromLayerPoint:p)); mark(p); DispatchQueue.main.asyncAfter(deadline:.now()+0.35) { [weak self] in self?.camera?.toggleLock() } } }
        @objc func light(_ g:UIPanGestureRecognizer) { if g.state == .began { initialEV = camera?.exposure ?? 0 }; let ev = max(-2,min(2,initialEV-Double(g.translation(in:self).y)/70)); camera?.setExposure(ev); evLabel.text = String(format:"%+.1f EV",ev); evLabel.frame = CGRect(x:max(0,sun.frame.minX-65),y:sun.frame.midY-12,width:65,height:24); evLabel.textColor = .systemYellow; evLabel.font = .systemFont(ofSize:12); evLabel.isHidden = false; token += 1; let t = token; if g.state == .ended || g.state == .cancelled { DispatchQueue.main.asyncAfter(deadline:.now()+3) { [weak self] in guard let self, self.token == t else { return }; self.target.isHidden = true; self.sun.isHidden = true; self.exposureTrack.isHidden = true; self.evLabel.isHidden = true } } }
    }
    func makeUIView(context: Context) -> Surface {
        let v = Surface(); v.camera = camera; v.preview.session = camera.session; v.preview.videoGravity = .resizeAspectFill
        v.addSubview(v.target); v.addSubview(v.exposureTrack); v.addSubview(v.sun); v.addSubview(v.evLabel); v.exposureTrack.isHidden = true; v.evLabel.isHidden = true; v.target.isHidden = true; v.sun.isHidden = true
        v.sun.isUserInteractionEnabled = true; v.sun.addGestureRecognizer(UIPanGestureRecognizer(target:v,action:#selector(Surface.light(_:))))
        let tap = UITapGestureRecognizer(target:v,action:#selector(Surface.tap(_:))); let hold = UILongPressGestureRecognizer(target:v,action:#selector(Surface.hold(_:))); tap.require(toFail:hold); v.addGestureRecognizer(tap); v.addGestureRecognizer(hold); return v
    }
    func updateUIView(_ v: Surface, context: Context) {
        v.orientation = orientation
        v.applyPreviewOrientation()
        v.recoverPreviewIfNeeded(recoveryRequest)
    }
}
struct CameraView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject var camera = Camera()
    @State var video = false
    @State var pano = false
    @State var pro = false
    @State var manualISO = 100.0
    @State var manualSpeed = 60.0
    @State var manualWB = 5500.0
    @State var galleryItem: PhotosPickerItem?
    @State var galleryImage: UIImage?
    @State var galleryVideo: URL?
    @State var galleryError = ""
    @State var galleryLoading = false
    @AppStorage("level") var level = false
    @StateObject var horizon = Horizon()
    var gallery: some View { NavigationStack { VStack {
        PhotosPicker(selection:$galleryItem,matching:.any(of:[.images,.videos])) { Label("Chọn ảnh hoặc video trong thư viện",systemImage:"photo.on.rectangle") }.padding()
        if galleryLoading { ProgressView() }
        if let url = galleryVideo { VideoPlayer(player:AVPlayer(url:url)) }
        else if let img = galleryImage ?? camera.thumbnail { Image(uiImage:img).resizable().scaledToFit()
            Text("\(Int(img.size.width * img.scale)) × \(Int(img.size.height * img.scale)) px").font(.caption).foregroundStyle(.secondary) }
        else { ContentUnavailableView("Thư viện ảnh",systemImage:"photo.on.rectangle") }
        Text(galleryError).font(.caption)
    }.navigationTitle("Ảnh & Video").toolbar { ToolbarItem(placement:.confirmationAction) { Button("Xong") { showPhoto = false } } }
    .onChange(of:galleryItem) { _, item in
        guard let item else { return }; galleryLoading = true; galleryError = ""; galleryVideo = nil; galleryImage = nil
        Task { defer { galleryLoading = false }; do {
            if item.supportedContentTypes.contains(where:{$0.conforms(to:.movie)}) { if let movie = try await item.loadTransferable(type:GalleryMovie.self) { if galleryItem == item { galleryVideo = movie.url } } }
            else if let data = try await item.loadTransferable(type:Data.self) { if galleryItem == item { galleryImage = UIImage(data:data) } }
        } catch { galleryError = error.localizedDescription } }
    } } }
    var proView: some View { NavigationStack { Form {
        Section("Phơi sáng") {
            Text("ISO \(Int(camera.iso))"); Slider(value:$manualISO,in:25...1600,step:25)
            Text("Tốc độ 1/\(Int(manualSpeed)) s"); Slider(value:$manualSpeed,in:15...1000,step:5)
            Button("Áp dụng ISO / màn trập") { camera.manualExposure(manualISO,1/manualSpeed) }
        }
        Section("Cân bằng trắng") { Text("\(Int(manualWB)) K"); Slider(value:$manualWB,in:2500...9000,step:100); Button("Áp dụng WB") { camera.whiteBalance(manualWB) } }
        Section("Lấy nét tay") { Slider(value:$focusPosition,in:0...1); Button("Áp dụng lấy nét") { camera.manualFocus(focusPosition) } }
        Button("Trở về tự động") { camera.autoControls() }
    }.navigationTitle("Chỉnh tay").toolbar { ToolbarItem(placement:.confirmationAction) { Button("Xong") { pro = false } } } } }
    @AppStorage("grid") var grid = true
    @AppStorage("ratio") var ratio = "4:3"
    @AppStorage("format") var format = "JPEG"
    @AppStorage("quality") var quality = "Cao"
    @AppStorage("pixels") var pixels = 0
    @AppStorage("timer") var timer = 0
    @State var settings = false
    @State var countdown = 0
    @State var elapsed = 0
    @AppStorage("videoResolution") var resolution = "1080p"
    @AppStorage("videoFPS") var fps = 30
    @State var showPhoto = false
    let clock = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
    func shutter() {
        if !camera.recording { camera.orient(horizon.deviceOrientation) }
        if pano { if !camera.panoActive { camera.beginPano() } else { camera.capture(ratio: "4:3") }; return }; if video { camera.playbackRate = slow ? 0.25 : lapse ? Double(lapseRate) : 1; camera.video(); return }
        guard countdown == 0 else { return }
        if timer == 0 { if burstMode { camera.burst(ratio: ratio) } else { camera.capture(ratio: ratio) }; return }
        countdown = timer
    }
    var settingsView: some View { NavigationStack { Form {
        Section("Ảnh") {
            Picker("Tỷ lệ", selection: $ratio) { ForEach(["4:3","16:9","1:1","3:2","5:4","21:9"], id: \.self) { Text(ratioLabel($0,landscape:landscape)).tag($0) } }
            Picker("Kích thước cạnh dài", selection: $pixels) { Text("Gốc").tag(0); Text("2048 px").tag(2048); Text("1080 px").tag(1080) }
            Picker("Định dạng", selection: $format) { Text("JPEG").tag("JPEG"); Text("HEIC").tag("HEIC"); Text("RAW/DNG").tag("RAW") }
            if format == "RAW" { Text("RAW/DNG giữ toàn bộ cảm biến. Chọn JPEG hoặc HEIC để lưu theo khung ngắm.").font(.caption) }
            Picker("Ưu tiên chụp", selection: $quality) { Text("Chất lượng cao").tag("Cao"); Text("Nhanh").tag("Nhanh") }
            Toggle("Chụp liên tiếp 5 ảnh",isOn:$burstMode)
            Toggle("Tăng chi tiết sáng tối (ảnh đơn)",isOn:$enhance)
            Toggle("Ghi ngày giờ",isOn:$stamp)
            Picker("Bộ lọc ảnh lưu",selection:$effect) { ForEach(["Gốc","Film","B&W","Vintage","Cinematic"],id:\.self) { Text($0) } }
            Picker("Hẹn giờ", selection: $timer) { ForEach([0,3,5,10], id: \.self) { Text($0 == 0 ? "Tắt" : "\($0) giây").tag($0) } }
        }
        Section("Video") {
            Toggle("Khóa cân bằng trắng khi quay",isOn:$lockWBVideo)
            Picker("Bitrate",selection:$videoBitrate) { Text("Tự động").tag(0); Text("10 Mbps").tag(10); Text("25 Mbps").tag(25); Text("50 Mbps").tag(50) }
            Toggle("Chống rung tự động",isOn:$stabilize)
            Picker("Time-lapse",selection:$lapseRate) { ForEach([5,10,30,60,120],id:\.self) { Text("\($0)x").tag($0) } }
            Picker("Codec",selection:$codec) { Text("HEVC").tag("HEVC"); Text("H.264").tag("H.264") }
            Picker("Độ phân giải", selection: $resolution) { ForEach(["720p","1080p","4K"], id: \.self) { Text($0) } }
            Picker("FPS", selection: $fps) { ForEach([24,30,60,120,240], id: \.self) { Text("\($0)").tag($0) } }
            Button("Áp dụng video") { camera.configureVideo(resolution, fps) }
            Text("Đang áp dụng: \(camera.resolution) / \(camera.fps) fps").font(.caption)
        }
        Section("Giao diện") { Toggle("Lưới bố cục", isOn: $grid); Picker("Kiểu lưới",selection:$gridCount) { Text("3 × 3").tag(3); Text("4 × 4").tag(4) }; Toggle("Làm tối ngoài khung ảnh",isOn:$dimOutside); Toggle("Tự chuyển ống kính",isOn:$autoLens); Toggle("Cân bằng đường chân trời",isOn:$level) }
    }.navigationTitle("Cài đặt").toolbar { ToolbarItem(placement: .confirmationAction) { Button("Xong") { settings = false } } } } }
    @State var base = 1.0
    @AppStorage("dimOutside") var dimOutside = true
    @AppStorage("stabilize") var stabilize = true
    @AppStorage("codec") var codec = "HEVC"
    @State var focusPosition = 0.5
    @AppStorage("effect") var effect = "Gốc"
    @AppStorage("stamp") var stamp = false
    @AppStorage("enhance") var enhance = false
    @AppStorage("burst") var burstMode = false
    @State var slow = false
    @State var lapse = false
    @State var pinchStart: Double? = nil
    @AppStorage("gridCount") var gridCount = 3
    @AppStorage("lockWBVideo") var lockWBVideo = false
    @AppStorage("videoBitrate") var videoBitrate = 0
    @AppStorage("autoLens") var autoLens = true
    @AppStorage("lapseRate") var lapseRate = 30
    @State var orientation: AVCaptureVideoOrientation = .portrait
    var controlAngle: Angle { switch orientation { case .landscapeLeft: return .degrees(-90); case .landscapeRight: return .degrees(90); case .portraitUpsideDown: return .degrees(180); default: return .zero } }
    var landscape: Bool { orientation == .landscapeLeft || orientation == .landscapeRight }
    var frameAspect: CGFloat { let a:CGFloat = video ? 9.0/16 : pano ? 3.0/4 : photoAspect(ratio); return a }
    var viewfinder: some View { GeometryReader { g in
        let w = min(g.size.width,g.size.height*frameAspect)
        let h = w/frameAspect
        let rect = CGRect(x:(g.size.width-w)/2,y:(g.size.height-h)/2,width:w,height:h)
        let sensorAspect = camera.previewAspect
        let previewWidth = max(w,h*sensorAspect)
        let previewHeight = previewWidth/sensorAspect
        ZStack {
            Preview(camera:camera,orientation:.portrait,recoveryRequest:camera.previewRecoveryRequest).frame(width:previewWidth,height:previewHeight).gesture(MagnificationGesture().onChanged { if pinchStart == nil { pinchStart = camera.lens*camera.zoom }; camera.absoluteZoom((pinchStart ?? 1)*Double($0)) }.onEnded { _ in pinchStart = nil; base = camera.lens * camera.zoom })
            Path { p in p.addRect(CGRect(origin:.zero,size:g.size)); p.addRect(rect) }.fill(Color.black.opacity(dimOutside ? 0.72 : 1),style:FillStyle(eoFill:true)).allowsHitTesting(false)
            Rectangle().stroke(.white.opacity(0.4),lineWidth:1).frame(width:w,height:h).allowsHitTesting(false)
            if grid { GeometryReader { area in
                Path { p in
                    let count = max(2,gridCount)
                    for i in 1..<count {
                        let x = area.size.width*CGFloat(i)/CGFloat(count)
                        let y = area.size.height*CGFloat(i)/CGFloat(count)
                        p.move(to:CGPoint(x:x,y:0)); p.addLine(to:CGPoint(x:x,y:area.size.height))
                        p.move(to:CGPoint(x:0,y:y)); p.addLine(to:CGPoint(x:area.size.width,y:y))
                    }
                }.stroke(.white.opacity(0.4),lineWidth:1)
            }.frame(width:w,height:h).allowsHitTesting(false) }
            if level { Rectangle().fill(abs(horizon.angle)<0.035 ? Color.green : Color.yellow).frame(width:90,height:2).rotationEffect(.radians(horizon.angle)).allowsHitTesting(false) }
            if countdown > 0 { Text("\(countdown)").font(.system(size:80,weight:.bold)) }
        }.frame(width:g.size.width,height:g.size.height).clipped()
    } }
    var body: some View { ZStack { Color.black.ignoresSafeArea(); viewfinder.ignoresSafeArea(); VStack(spacing: 10) {
        HStack { Button { camera.toggleTorch() } label: { Image(systemName: camera.torch ? "bolt.fill" : "bolt.slash").rotationEffect(controlAngle) }; Spacer(); Text(camera.recording ? String(format:"%02d:%02d",elapsed/60,elapsed%60) : "DualCam Pro").bold().rotationEffect(controlAngle); Spacer(); Button { settings = true } label: { Image(systemName: "gearshape").rotationEffect(controlAngle) }.disabled(camera.recording) }.padding(.horizontal)
        Spacer(minLength: 0)
        if !video && !pano { Button { let choices = ["4:3","16:9","1:1","3:2","5:4","21:9"]; ratio = choices[((choices.firstIndex(of:ratio) ?? 0)+1)%choices.count] } label: { Text(ratioLabel(ratio,landscape:landscape)).rotationEffect(controlAngle).font(.caption.bold()).padding(8).background(.black.opacity(0.55),in:Capsule()) }.disabled(countdown > 0) }
        HStack { ForEach([0.5,3.0],id:\.self) { lens in
            Button { camera.select(lens); base = lens; if video { camera.configureVideo(resolution,slow ? 120 : lapse ? 30 : fps) } } label: {
                Text(String(format:"%gx",lens)).font(.caption.bold()).rotationEffect(controlAngle).padding(12).background(.black.opacity(0.6),in:Circle()).foregroundStyle(camera.lens == lens && !camera.front ? .yellow : .white)
            }.disabled(camera.recording || camera.panoActive)
        }
        Text(String(format:"%.1fx",camera.lens*camera.zoom)).font(.caption.monospacedDigit()).rotationEffect(controlAngle)
        }
        ScrollView(.horizontal,showsIndicators:false) { HStack(spacing:20) {
            Button { video = true; pano = false; slow = false; lapse = true; camera.configureVideo(resolution,30) } label: { Text("TIME-LAPSE").rotationEffect(controlAngle) }.foregroundStyle(lapse ? .yellow : .white)
            Button { video = true; pano = false; slow = true; lapse = false; camera.configureVideo("1080p",120) } label: { Text("SLO-MO").rotationEffect(controlAngle) }.foregroundStyle(slow ? .yellow : .white)
            Button { video = true; pano = false; slow = false; lapse = false; camera.configureVideo(resolution,fps) } label: { Text("VIDEO").rotationEffect(controlAngle) }.foregroundStyle(video && !slow && !lapse ? .yellow : .white)
            Button { video = false; pano = false; slow = false; lapse = false } label: { Text("ẢNH").rotationEffect(controlAngle) }.foregroundStyle(!video && !pano ? .yellow : .white)
            Button { pano = true; video = false; slow = false; lapse = false } label: { Text("PANO").rotationEffect(controlAngle) }.foregroundStyle(pano ? .yellow : .white)
            Button { pro = true } label: { Text("PRO").rotationEffect(controlAngle) }
        }.padding(.horizontal) }.font(.caption.bold()).disabled(camera.recording || camera.panoActive)
        if video && camera.recording { Button { camera.capture(ratio: "16:9") } label: { Label("Chụp ảnh",systemImage:"camera").rotationEffect(controlAngle) }.font(.caption) }
        if pano { HStack { Text(camera.panoActive ? "Ảnh: \(camera.panoCount) / 12" : "Bấm chụp để bắt đầu"); if camera.panoActive { Button("Ghép & lưu") { camera.finishPano() } } }.font(.caption) }
        HStack { Button { galleryItem = nil; galleryImage = nil; galleryVideo = nil; galleryError = ""; showPhoto = true } label: { if let image = camera.thumbnail { Image(uiImage:image).resizable().scaledToFill().frame(width:44,height:44).clipped().cornerRadius(8).rotationEffect(controlAngle) } else { Image(systemName:"photo.on.rectangle").rotationEffect(controlAngle).frame(width:44,height:44) } }.accessibilityLabel("Xem ảnh nhanh"); Spacer()
        Button { shutter() } label: { ZStack { Circle().stroke(.white,lineWidth:3).frame(width:76,height:76); if camera.recording { RoundedRectangle(cornerRadius:5).fill(.red).frame(width:32,height:32) } else { Circle().fill(video ? .red : .white).frame(width:64,height:64) } } }.disabled(!camera.ready || countdown > 0)
        Spacer(); Button { camera.flip(); base = 1; if video { camera.configureVideo(resolution, fps) } } label: { Image(systemName:"arrow.triangle.2.circlepath.camera").rotationEffect(controlAngle).font(.system(size:23)).frame(width:44,height:44).background(.gray.opacity(0.25), in: Circle()) }.disabled(camera.recording || countdown > 0 || camera.panoActive).accessibilityLabel("Chuyển camera trước hoặc sau") }.padding(.horizontal,24)
        Text(camera.message).rotationEffect(controlAngle).font(.caption).frame(height:28)
    }.padding(.vertical,6) }.foregroundStyle(.white).preferredColorScheme(.dark).onChange(of: camera.recording && scenePhase == .active, initial: true) { _, keepAwake in
        UIApplication.shared.isIdleTimerDisabled = keepAwake
    }.onChange(of: scenePhase, initial: true) { _, phase in
        if phase == .active { camera.setForeground(true) }
        else if phase == .background { countdown = 0; camera.setForeground(false) }
    }.onReceive(NotificationCenter.default.publisher(for: AVCaptureSession.interruptionEndedNotification, object: camera.session).receive(on: DispatchQueue.main)) { _ in
        camera.recoverSession()
    }.onReceive(NotificationCenter.default.publisher(for: AVCaptureSession.runtimeErrorNotification, object: camera.session).receive(on: DispatchQueue.main)) { note in
        if let error = note.userInfo?[AVCaptureSessionErrorKey] as? AVError, error.code == .mediaServicesWereReset {
            camera.recoverSession(checkPreview: true)
        }
    }.sheet(isPresented:$settings) { settingsView }.sheet(isPresented:$showPhoto) { gallery }.sheet(isPresented:$pro) { proView }.onAppear { horizon.start(); UIDevice.current.beginGeneratingDeviceOrientationNotifications() }.onDisappear { UIApplication.shared.isIdleTimerDisabled = false; horizon.stop(); UIDevice.current.endGeneratingDeviceOrientationNotifications() }.onReceive(horizon.$deviceOrientation.removeDuplicates()) { value in orientation = value; if !camera.recording { camera.orient(value) } }.onReceive(clock) { _ in if camera.recording { elapsed += 1 } else { elapsed = 0 }; if countdown > 0 { countdown -= 1; if countdown == 0 { camera.orient(horizon.deviceOrientation); if burstMode { camera.burst(ratio: ratio) } else { camera.capture(ratio: ratio) } } } } }
}

final class Horizon: ObservableObject {
    private let motion = CMMotionManager()
    @Published var angle = 0.0
    @Published var deviceOrientation: AVCaptureVideoOrientation = .portrait
    func start() { guard motion.isDeviceMotionAvailable else { return }; motion.deviceMotionUpdateInterval = 0.1; motion.startDeviceMotionUpdates(to:.main) { [weak self] data,_ in if let g = data?.gravity { self?.angle = atan2(g.x,-g.y); guard max(abs(g.x),abs(g.y)) > 0.55, abs(abs(g.x)-abs(g.y)) > 0.15 else { return }; let next: AVCaptureVideoOrientation = abs(g.x) > abs(g.y) ? (g.x > 0 ? .landscapeLeft : .landscapeRight) : (g.y < 0 ? .portrait : .portraitUpsideDown); if self?.deviceOrientation != next { self?.deviceOrientation = next } } } }
    func stop() { motion.stopDeviceMotionUpdates() }
}
struct GalleryMovie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType:.movie) { movie in SentTransferredFile(movie.url) } importing: { received in
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(received.file.pathExtension)
            try FileManager.default.copyItem(at:received.file,to:url)
            return GalleryMovie(url:url)
        }
    }
}

private func photoUnits(_ ratio: String, landscape: Bool) -> CGSize {
    let portrait: CGSize
    switch ratio {
    case "16:9": portrait = CGSize(width: 9, height: 16)
    case "1:1": portrait = CGSize(width: 1, height: 1)
    case "3:2": portrait = CGSize(width: 2, height: 3)
    case "5:4": portrait = CGSize(width: 4, height: 5)
    case "21:9": portrait = CGSize(width: 3, height: 7)
    default: portrait = CGSize(width: 3, height: 4)
    }
    return landscape ? CGSize(width: portrait.height, height: portrait.width) : portrait
}

private func photoAspect(_ ratio: String) -> CGFloat {
    let unit = photoUnits(ratio, landscape: false)
    return unit.width / unit.height
}

private func photoTarget(_ size: CGSize, unit: CGSize, limit: Int) -> CGSize? {
    let available = min(size.width / unit.width, size.height / unit.height)
    let cap = limit > 0 ? CGFloat(limit) / max(unit.width, unit.height) : available
    let multiple = floor(min(available, cap))
    guard multiple >= 1 else { return nil }
    return CGSize(width: unit.width * multiple, height: unit.height * multiple)
}
private func ratioLabel(_ ratio:String,landscape:Bool) -> String { landscape ? ratio : ratio.split(separator:":").reversed().joined(separator:":") }
