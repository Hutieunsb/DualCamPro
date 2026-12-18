import SwiftUI
import AVFoundation
import Photos

@main struct DualCamApp: App { var body: some Scene { WindowGroup { CameraView() } } }
final class Camera: NSObject, ObservableObject, AVCapturePhotoCaptureDelegate, AVCaptureFileOutputRecordingDelegate {
    let session = AVCaptureSession()
    let queue = DispatchQueue(label: "camera.session")
    let photo = AVCapturePhotoOutput()
    let movie = AVCaptureMovieFileOutput()
    private var input: AVCaptureDeviceInput?
    @Published var lens = 0.5
    @Published var zoom = 1.0
    @Published var maximum = 1.0
    @Published var recording = false
    @Published var message = ""
    @Published var ready = false
    func report(_ text: String) { DispatchQueue.main.async { self.message = text } }
    func start() { AVCaptureDevice.requestAccess(for: .video) { ok in
        guard ok else { self.report("Cần cấp quyền camera"); return }
        AVCaptureDevice.requestAccess(for: .audio) { audio in
            self.queue.async {
                guard !self.session.isRunning else { return }
                self.session.beginConfiguration()
                self.session.sessionPreset = .high
                if self.session.canAddOutput(self.photo) { self.session.addOutput(self.photo) }
                if self.session.canAddOutput(self.movie) { self.session.addOutput(self.movie) }
                if audio, let mic = AVCaptureDevice.default(for: .audio), let i = try? AVCaptureDeviceInput(device: mic), self.session.canAddInput(i) { self.session.addInput(i) }
                self.session.commitConfiguration()
                self.changeLens(0.5)
                self.session.startRunning()
            }
        }
    } }
    private func changeLens(_ value: Double) {
        guard !movie.isRecording, let device = AVCaptureDevice.default(value == 0.5 ? .builtInUltraWideCamera : .builtInTelephotoCamera, for: .video, position: .back), let next = try? AVCaptureDeviceInput(device: device) else { report("Không mở được ống kính"); return }
        session.beginConfiguration()
        let old = input
        if let old { session.removeInput(old) }
        if session.canAddInput(next) { session.addInput(next); input = next } else { if let old, session.canAddInput(old) { session.addInput(old) }; session.commitConfiguration(); report("Không chuyển được camera"); return }
        session.commitConfiguration()
        do { try device.lockForConfiguration(); device.videoZoomFactor = 1; device.unlockForConfiguration() } catch { report(error.localizedDescription) }
        let maxZoom = Double(min(device.maxAvailableVideoZoomFactor, 8))
        DispatchQueue.main.async { self.lens = value; self.zoom = 1; self.maximum = maxZoom; self.ready = true }
    }
    func select(_ value: Double) { queue.async { self.changeLens(value) } }
    func setZoom(_ value: Double) { queue.async { guard let d = self.input?.device else { return }; do { try d.lockForConfiguration(); let z = min(max(CGFloat(value), 1), min(d.maxAvailableVideoZoomFactor, 8)); d.videoZoomFactor = z; d.unlockForConfiguration(); DispatchQueue.main.async { self.zoom = Double(z) } } catch { self.report(error.localizedDescription) } } }
    func focus(_ point: CGPoint) { queue.async { guard let d = self.input?.device else { return }; do { try d.lockForConfiguration(); defer { d.unlockForConfiguration() }; if d.isFocusPointOfInterestSupported && d.isFocusModeSupported(.autoFocus) { d.focusPointOfInterest = point; d.focusMode = .autoFocus }; if d.isExposurePointOfInterestSupported && d.isExposureModeSupported(.continuousAutoExposure) { d.exposurePointOfInterest = point; d.exposureMode = .continuousAutoExposure } } catch { self.report(error.localizedDescription) } } }
    func capture() { queue.async { guard self.input != nil, !self.movie.isRecording, self.photo.connection(with: .video)?.isActive == true else { return }; let s = AVCapturePhotoSettings(); s.photoQualityPrioritization = .balanced; self.photo.capturePhoto(with: s, delegate: self) } }
    func video() { queue.async { if self.movie.isRecording { self.movie.stopRecording(); return }; guard self.input != nil, self.movie.connection(with: .video)?.isActive == true else { return }; let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov"); self.movie.startRecording(to: url, recordingDelegate: self); DispatchQueue.main.async { self.recording = true } } }
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto p: AVCapturePhoto, error: Error?) { guard let data = p.fileDataRepresentation(), error == nil else { report(error?.localizedDescription ?? "Lỗi ảnh"); return }; PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in guard status == .authorized || status == .limited else { self.report("Cần quyền lưu ảnh"); return }; PHPhotoLibrary.shared().performChanges({ PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil) }) { ok, err in self.report(ok ? "Đã lưu ảnh" : (err?.localizedDescription ?? "Lỗi lưu ảnh")) } } }
    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo url: URL, from connections: [AVCaptureConnection], error: Error?) { DispatchQueue.main.async { self.recording = false }; if let error { report(error.localizedDescription); return }; PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in guard status == .authorized || status == .limited else { self.report("Cần quyền lưu video"); return }; PHPhotoLibrary.shared().performChanges({ PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url) }) { ok, err in if ok { try? FileManager.default.removeItem(at: url) }; self.report(ok ? "Đã lưu video" : (err?.localizedDescription ?? "Lỗi lưu video")) } } }
}
struct Preview: UIViewRepresentable {
    let camera: Camera
    class Surface: UIView { override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }; var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }; var camera: Camera?; @objc func tap(_ g: UITapGestureRecognizer) { camera?.focus(preview.captureDevicePointConverted(fromLayerPoint: g.location(in: self))) } }
    func makeUIView(context: Context) -> Surface { let v = Surface(); v.camera = camera; v.preview.session = camera.session; v.preview.videoGravity = .resizeAspectFill; v.addGestureRecognizer(UITapGestureRecognizer(target: v, action: #selector(Surface.tap(_:)))); return v }
    func updateUIView(_ v: Surface, context: Context) {}
}
struct CameraView: View {
    @StateObject var camera = Camera()
    @State var video = false
    @State var grid = true
    @State var base = 1.0
    var body: some View { VStack(spacing: 14) {
        HStack { Text("DualCam Pro").bold(); Spacer(); Button { grid.toggle() } label: { Image(systemName: "grid") } }.padding(.horizontal)
        ZStack { Preview(camera: camera).gesture(MagnificationGesture().onChanged { camera.setZoom(base * Double($0)) }.onEnded { _ in base = camera.zoom }); if grid { GeometryReader { g in Path { p in for i in 1...2 { let x = g.size.width * CGFloat(i)/3; let y = g.size.height * CGFloat(i)/3; p.move(to: CGPoint(x:x,y:0)); p.addLine(to: CGPoint(x:x,y:g.size.height)); p.move(to: CGPoint(x:0,y:y)); p.addLine(to: CGPoint(x:g.size.width,y:y)) } }.stroke(.white.opacity(0.4), lineWidth: 1) }.allowsHitTesting(false) } }.clipped()
        HStack { ForEach([0.5,3.0], id: \.self) { lens in Button { camera.select(lens); base = 1 } label: { Text(lens == 0.5 ? "0.5x" : "3x").padding(12).background(.gray.opacity(0.3), in: Circle()).foregroundStyle(camera.lens == lens ? .yellow : .white) }.disabled(camera.recording) } }
        HStack { Text(String(format:"%.1fx",camera.lens * camera.zoom)); Slider(value: Binding(get:{camera.zoom},set:{camera.setZoom($0); base = $0}), in: 1...max(1.01,camera.maximum)) }.padding(.horizontal)
        HStack(spacing: 30) { Button("ẢNH") { video = false }.foregroundStyle(video ? .white : .yellow); Button("VIDEO") { video = true }.foregroundStyle(video ? .yellow : .white) }.disabled(camera.recording)
        Button { if video { camera.video() } else { camera.capture() } } label: { ZStack { Circle().stroke(.white,lineWidth:3).frame(width:76,height:76); if camera.recording { RoundedRectangle(cornerRadius:5).fill(.red).frame(width:32,height:32) } else { Circle().fill(video ? .red : .white).frame(width:64,height:64) } } }.disabled(!camera.ready)
        Text(camera.message).font(.caption).frame(height:28)
    }.foregroundStyle(.white).background(.black).preferredColorScheme(.dark).task { camera.start() } }
}
