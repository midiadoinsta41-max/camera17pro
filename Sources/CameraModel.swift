import AVFoundation
import Photos
import UIKit

enum CaptureMode: String, CaseIterable, Identifiable {
    case photo, video
    var id: String { rawValue }
    var title: String { self == .photo ? "FOTO" : "VÍDEO" }
}

struct VideoPreset: Identifiable, Hashable {
    let width: Int, height: Int, fps: Int
    var id: String { "\(width)x\(height)@\(fps)" }
    var label: String { (height == 2160 ? "4K" : "1080p") + " · \(fps) fps" }
}

struct MicOption: Identifiable, Hashable {
    let id: String
    let name: String
}

final class CameraModel: NSObject, ObservableObject {
    // MARK: Sessão (acessada só na sessionQueue, exceto onde indicado)
    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.flupy.camera17pro.session")
    private var videoInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?
    private let photoOutput = AVCapturePhotoOutput()
    private let movieOutput = AVCaptureMovieFileOutput()
    private var configured = false
    private var isVideoMode = false
    private var displayScale: CGFloat = 1
    private var zoomQ: CGFloat = 1
    private var timer: Timer?

    static let allPresets: [VideoPreset] = [
        VideoPreset(width: 1920, height: 1080, fps: 30),
        VideoPreset(width: 1920, height: 1080, fps: 60),
        VideoPreset(width: 3840, height: 2160, fps: 24),
        VideoPreset(width: 3840, height: 2160, fps: 30),
        VideoPreset(width: 3840, height: 2160, fps: 60)
    ]
    static let shutterDenominators: [Double] = [2, 4, 8, 15, 30, 60, 125, 250, 500, 1000, 2000, 4000]

    // MARK: Estado da interface (main)
    @Published var cameraDenied = false
    @Published var mode: CaptureMode = .photo
    @Published var position: AVCaptureDevice.Position = .back
    @Published var isRecording = false
    @Published var recordingSeconds = 0
    @Published var statusMessage: String?
    @Published var focusPoint: CGPoint?
    @Published var lastThumbnail: UIImage?
    @Published var hasFlash = false
    @Published var flashOn = false

    @Published var zoomDisplay: CGFloat = 1
    @Published var lensStops: [CGFloat] = [1]

    @Published var manualExposureSupported = false
    @Published var manualExposure = false
    @Published var exposureBias: Float = 0
    @Published var biasRange: ClosedRange<Float> = -3...3
    @Published var isoValue: Float = 100
    @Published var isoRange: ClosedRange<Float> = 25...1600
    @Published var shutterIndex: Double = 5

    @Published var manualWBSupported = false
    @Published var wbAuto = true
    @Published var wbKelvin: Float = 5000

    @Published var manualFocusSupported = false
    @Published var focusAuto = true
    @Published var focusLens: Float = 0.5

    @Published var presets: [VideoPreset] = []
    @Published var selectedPresetID = "3840x2160@30"
    @Published var hdrSupported = false
    @Published var hdrOn = true
    @Published var stabilizationOn = true

    @Published var micMuted = false
    @Published var mics: [MicOption] = []
    @Published var selectedMic = ""

    // MARK: Ciclo de vida
    override init() {
        super.init()
        let nc = NotificationCenter.default
        nc.addObserver(forName: .AVCaptureSessionWasInterrupted, object: session, queue: .main) { [weak self] _ in
            self?.toast("Câmera interrompida por outro app ou chamada.")
        }
        nc.addObserver(forName: .AVCaptureSessionRuntimeError, object: session, queue: nil) { [weak self] _ in
            self?.sessionQueue.async {
                if let s = self?.session, !s.isRunning { s.startRunning() }
            }
        }
        nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
            if self?.mode == .video { self?.refreshMics() }
        }
    }

    func start() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: configureAndRun()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { ok in
                if ok { self.configureAndRun() } else { DispatchQueue.main.async { self.cameraDenied = true } }
            }
        default:
            DispatchQueue.main.async { self.cameraDenied = true }
        }
    }

    func stop() {
        sessionQueue.async { if self.session.isRunning { self.session.stopRunning() } }
    }

    private func configureAndRun() {
        sessionQueue.async {
            if self.configured {
                if !self.session.isRunning { self.session.startRunning() }
                return
            }
            self.configured = true
            self.session.automaticallyConfiguresApplicationAudioSession = false
            self.setupDevice(position: .back)
            self.session.startRunning()
        }
    }

    // MARK: Dispositivo
    private func setupDevice(position: AVCaptureDevice.Position) {
        let types: [AVCaptureDevice.DeviceType] = position == .back
            ? [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera]
            : [.builtInWideAngleCamera]
        guard let device = types.compactMap({ AVCaptureDevice.default($0, for: .video, position: position) }).first,
              let input = try? AVCaptureDeviceInput(device: device) else {
            toast("Câmera indisponível.")
            return
        }
        session.beginConfiguration()
        session.sessionPreset = isVideoMode ? .high : .photo
        if let old = videoInput { session.removeInput(old) }
        if session.canAddInput(input) { session.addInput(input); videoInput = input }
        if !session.outputs.contains(photoOutput), session.canAddOutput(photoOutput) { session.addOutput(photoOutput) }
        if !session.outputs.contains(movieOutput), session.canAddOutput(movieOutput) { session.addOutput(movieOutput) }
        session.commitConfiguration()

        let outputs: [AVCaptureOutput] = [photoOutput, movieOutput]
        for o in outputs {
            if let c = o.connection(with: .video), c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
        }

        let hasUltra = device.constituentDevices.contains { $0.deviceType == .builtInUltraWideCamera }
        let hasTele = device.constituentDevices.contains { $0.deviceType == .builtInTelephotoCamera }
        displayScale = hasUltra ? 0.5 : 1
        var stops: [CGFloat] = []
        if hasUltra { stops.append(0.5) }
        stops.append(1)
        if position == .back { stops.append(2) }
        if hasTele { stops.append(3) }
        stops = stops.filter {
            $0 / displayScale >= device.minAvailableVideoZoomFactor && $0 / displayScale <= device.maxAvailableVideoZoomFactor
        }
        applyZoomOnQueue(display: 1, animated: false)
        publishDeviceInfo(device, stops: stops)
    }

    private func publishDeviceInfo(_ d: AVCaptureDevice, stops: [CGFloat]? = nil) {
        let f = d.activeFormat
        let isoR: ClosedRange<Float> = f.minISO...max(f.maxISO, f.minISO + 1)
        let biasR: ClosedRange<Float> = max(d.minExposureTargetBias, -4)...min(d.maxExposureTargetBias, 4)
        let list = Self.allPresets.filter { p in d.formats.contains { Self.matches($0, p) } }
        let hdrOK = d.formats.contains { $0.isVideoHDRSupported }
        let flash = d.hasFlash || d.hasTorch
        let mExp = d.isExposureModeSupported(.custom)
        let mWB = d.isLockingWhiteBalanceWithCustomDeviceGainsSupported
        let mFocus = d.isLockingFocusWithCustomLensPositionSupported
        DispatchQueue.main.async {
            self.isoRange = isoR
            self.biasRange = biasR
            self.presets = list
            if !list.contains(where: { $0.id == self.selectedPresetID }) {
                self.selectedPresetID = (list.first { $0.id == "3840x2160@30" } ?? list.first)?.id ?? ""
            }
            self.hdrSupported = hdrOK
            self.hasFlash = flash
            self.manualExposureSupported = mExp
            self.manualWBSupported = mWB
            self.manualFocusSupported = mFocus
            if let s = stops { self.lensStops = s }
        }
    }

    static func matches(_ f: AVCaptureDevice.Format, _ p: VideoPreset) -> Bool {
        let dim = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
        return Int(dim.width) == p.width && Int(dim.height) == p.height &&
            f.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= Double(p.fps) && $0.maxFrameRate >= Double(p.fps) }
    }

    // MARK: Modos e câmera
    func setMode(_ m: CaptureMode) {
        guard m != mode, !isRecording else { return }
        mode = m
        let video = m == .video
        let presetID = selectedPresetID, hdr = hdrOn, flash = flashOn
        let work = {
            self.sessionQueue.async {
                self.isVideoMode = video
                self.session.beginConfiguration()
                self.session.sessionPreset = video ? .high : .photo
                if video { self.addAudioIfNeeded() } else { self.removeAudio() }
                self.session.commitConfiguration()
                if video { self.applyFormat(presetID, hdr) }
                if let d = self.videoInput?.device {
                    if d.hasTorch {
                        try? d.lockForConfiguration()
                        d.torchMode = (video && flash) ? .on : .off
                        d.unlockForConfiguration()
                    }
                    self.applyZoomOnQueue(display: self.zoomQ, animated: false)
                    self.publishDeviceInfo(d)
                }
                DispatchQueue.main.async { self.reapply() }
            }
        }
        if video { ensureMic(work) } else { work() }
    }

    func flipCamera() {
        guard !isRecording else { return }
        let newPos: AVCaptureDevice.Position = position == .back ? .front : .back
        position = newPos
        let video = mode == .video, presetID = selectedPresetID, hdr = hdrOn
        sessionQueue.async {
            self.setupDevice(position: newPos)
            if video { self.applyFormat(presetID, hdr) }
            DispatchQueue.main.async { self.reapply() }
        }
    }

    private func reapply() {
        applyExposure(); applyWB(); applyFocus()
    }

    // MARK: Zoom
    func setZoom(display: CGFloat, animated: Bool = false) {
        sessionQueue.async { self.applyZoomOnQueue(display: display, animated: animated) }
    }

    private func applyZoomOnQueue(display: CGFloat, animated: Bool) {
        guard let d = videoInput?.device else { return }
        let maxF = min(d.maxAvailableVideoZoomFactor, 15 / displayScale)
        let f = min(max(display / displayScale, d.minAvailableVideoZoomFactor), maxF)
        do {
            try d.lockForConfiguration()
            defer { d.unlockForConfiguration() }
            if animated { d.ramp(toVideoZoomFactor: f, withRate: 8) }
            else { d.cancelVideoZoomRamp(); d.videoZoomFactor = f }
        } catch {}
        zoomQ = f * displayScale
        let shown = zoomQ
        DispatchQueue.main.async { self.zoomDisplay = shown }
    }

    // MARK: Foco, exposição, balanço de branco
    func focus(devicePoint: CGPoint, layerPoint: CGPoint) {
        DispatchQueue.main.async {
            self.focusPoint = layerPoint
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { self.focusPoint = nil }
        }
        let manualF = !focusAuto, manualE = manualExposure
        sessionQueue.async {
            guard let d = self.videoInput?.device else { return }
            do {
                try d.lockForConfiguration()
                defer { d.unlockForConfiguration() }
                if d.isFocusPointOfInterestSupported && !manualF {
                    d.focusPointOfInterest = devicePoint
                    if d.isFocusModeSupported(.autoFocus) { d.focusMode = .autoFocus }
                }
                if d.isExposurePointOfInterestSupported && !manualE {
                    d.exposurePointOfInterest = devicePoint
                    if d.isExposureModeSupported(.autoExpose) { d.exposureMode = .autoExpose }
                }
            } catch {}
        }
    }

    func manualExposureChanged() {
        if manualExposure {
            sessionQueue.async {
                guard let d = self.videoInput?.device else { return }
                let iso = d.iso
                let secs = CMTimeGetSeconds(d.exposureDuration)
                var best = 0
                var diff = Double.greatestFiniteMagnitude
                for (i, den) in Self.shutterDenominators.enumerated() {
                    let dd = abs(1 / den - secs)
                    if dd < diff { diff = dd; best = i }
                }
                DispatchQueue.main.async {
                    self.isoValue = min(max(iso, self.isoRange.lowerBound), self.isoRange.upperBound)
                    self.shutterIndex = Double(best)
                    self.applyExposure()
                }
            }
        } else {
            applyExposure()
        }
    }

    func applyExposure() {
        let manual = manualExposure, bias = exposureBias, iso = isoValue
        let idx = min(max(Int(shutterIndex), 0), Self.shutterDenominators.count - 1)
        let secs = 1 / Self.shutterDenominators[idx]
        sessionQueue.async {
            guard let d = self.videoInput?.device else { return }
            do {
                try d.lockForConfiguration()
                defer { d.unlockForConfiguration() }
                if manual && d.isExposureModeSupported(.custom) {
                    let f = d.activeFormat
                    var dur = CMTime(seconds: secs, preferredTimescale: 1_000_000)
                    dur = CMTimeMaximum(CMTimeMinimum(dur, f.maxExposureDuration), f.minExposureDuration)
                    d.setExposureModeCustom(duration: dur, iso: min(max(iso, f.minISO), f.maxISO), completionHandler: nil)
                } else {
                    if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
                    let b = min(max(bias, d.minExposureTargetBias), d.maxExposureTargetBias)
                    d.setExposureTargetBias(b, completionHandler: nil)
                }
            } catch {}
        }
    }

    func applyWB() {
        let auto = wbAuto, k = wbKelvin
        sessionQueue.async {
            guard let d = self.videoInput?.device else { return }
            do {
                try d.lockForConfiguration()
                defer { d.unlockForConfiguration() }
                if auto {
                    if d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { d.whiteBalanceMode = .continuousAutoWhiteBalance }
                } else if d.isLockingWhiteBalanceWithCustomDeviceGainsSupported {
                    let tt = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: k, tint: 0)
                    var g = d.deviceWhiteBalanceGains(for: tt)
                    let m = d.maxWhiteBalanceGain
                    g.redGain = min(max(g.redGain, 1), m)
                    g.greenGain = min(max(g.greenGain, 1), m)
                    g.blueGain = min(max(g.blueGain, 1), m)
                    d.setWhiteBalanceModeLocked(with: g, completionHandler: nil)
                }
            } catch {}
        }
    }

    func applyFocus() {
        let auto = focusAuto, pos = focusLens
        sessionQueue.async {
            guard let d = self.videoInput?.device else { return }
            do {
                try d.lockForConfiguration()
                defer { d.unlockForConfiguration() }
                if auto {
                    if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
                } else if d.isLockingFocusWithCustomLensPositionSupported {
                    d.setFocusModeLocked(lensPosition: pos, completionHandler: nil)
                }
            } catch {}
        }
    }

    func toggleFlash() {
        flashOn.toggle()
        guard mode == .video else { return }
        let on = flashOn
        sessionQueue.async {
            guard let d = self.videoInput?.device, d.hasTorch else { return }
            try? d.lockForConfiguration()
            d.torchMode = on ? .on : .off
            d.unlockForConfiguration()
        }
    }

    // MARK: Formato de vídeo / HDR
    func applyPresetChange() {
        guard mode == .video else { return }
        let id = selectedPresetID, hdr = hdrOn
        sessionQueue.async {
            self.applyFormat(id, hdr)
            self.applyZoomOnQueue(display: self.zoomQ, animated: false)
            if let d = self.videoInput?.device { self.publishDeviceInfo(d) }
            DispatchQueue.main.async { self.reapply() }
        }
    }

    private func applyFormat(_ id: String, _ hdr: Bool) {
        guard let d = videoInput?.device, let p = Self.allPresets.first(where: { $0.id == id }) else { return }
        let cands = d.formats.filter { Self.matches($0, p) }
        guard let fmt = cands.last(where: { !hdr || $0.isVideoHDRSupported }) ?? cands.last else { return }
        do {
            try d.lockForConfiguration()
            defer { d.unlockForConfiguration() }
            d.activeFormat = fmt
            let dur = CMTime(value: 1, timescale: CMTimeScale(p.fps))
            d.activeVideoMinFrameDuration = dur
            d.activeVideoMaxFrameDuration = dur
            if fmt.isVideoHDRSupported {
                d.automaticallyAdjustsVideoHDREnabled = false
                d.isVideoHDREnabled = hdr
            }
        } catch {
            toast("Não foi possível aplicar o formato de vídeo.")
        }
    }

    // MARK: Áudio
    private func ensureMic(_ done: @escaping () -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { ok in
                if !ok { self.toast("Sem acesso ao microfone: o vídeo será gravado sem áudio.") }
                done()
            }
        case .denied, .restricted:
            toast("Sem acesso ao microfone: o vídeo será gravado sem áudio.")
            done()
        default:
            done()
        }
    }

    private func addAudioIfNeeded() {
        guard audioInput == nil,
              AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
              let mic = AVCaptureDevice.default(for: .audio),
              let input = try? AVCaptureDeviceInput(device: mic) else { return }
        let a = AVAudioSession.sharedInstance()
        try? a.setCategory(.playAndRecord, mode: .videoRecording, options: [.allowBluetooth, .defaultToSpeaker])
        try? a.setActive(true)
        if session.canAddInput(input) { session.addInput(input); audioInput = input }
        refreshMics()
    }

    private func removeAudio() {
        if let a = audioInput { session.removeInput(a); audioInput = nil }
    }

    func refreshMics() {
        let s = AVAudioSession.sharedInstance()
        let list = (s.availableInputs ?? []).map { MicOption(id: $0.uid, name: $0.portName) }
        let cur = s.currentRoute.inputs.first?.uid ?? ""
        DispatchQueue.main.async { self.mics = list; self.selectedMic = cur }
    }

    func selectMic(_ id: String) {
        let s = AVAudioSession.sharedInstance()
        if let p = s.availableInputs?.first(where: { $0.uid == id }) { try? s.setPreferredInput(p) }
    }

    func applyMute() {
        let m = micMuted
        sessionQueue.async { self.movieOutput.connection(with: .audio)?.isEnabled = !m }
    }

    // MARK: Captura
    func shutterTapped() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        if mode == .video && isRecording {
            sessionQueue.async { if self.movieOutput.isRecording { self.movieOutput.stopRecording() } }
            return
        }
        ensurePhotosAccess { ok in
            guard ok else { return }
            DispatchQueue.main.async {
                if self.mode == .photo { self.capturePhoto() } else { self.startRecording() }
            }
        }
    }

    private func capturePhoto() {
        let flash = flashOn
        sessionQueue.async {
            let s = AVCapturePhotoSettings()
            if self.photoOutput.supportedFlashModes.contains(.on) { s.flashMode = flash ? .on : .off }
            self.photoOutput.capturePhoto(with: s, delegate: self)
        }
    }

    private func startRecording() {
        let muted = micMuted, stab = stabilizationOn
        sessionQueue.async {
            guard self.isVideoMode, !self.movieOutput.isRecording else { return }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mov")
            if let c = self.movieOutput.connection(with: .video), c.isVideoStabilizationSupported {
                c.preferredVideoStabilizationMode = stab ? .auto : .off
            }
            self.movieOutput.connection(with: .audio)?.isEnabled = !muted
            self.movieOutput.startRecording(to: url, recordingDelegate: self)
        }
    }

    private func ensurePhotosAccess(_ done: @escaping (Bool) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { s in
            let ok = s == .authorized || s == .limited
            if !ok { self.toast("Permita o acesso às Fotos em Ajustes para salvar.") }
            done(ok)
        }
    }

    func toast(_ s: String) {
        DispatchQueue.main.async {
            self.statusMessage = s
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                if self.statusMessage == s { self.statusMessage = nil }
            }
        }
    }

    private func videoThumb(_ url: URL) -> UIImage? {
        let g = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        g.appliesPreferredTrackTransform = true
        g.maximumSize = CGSize(width: 160, height: 160)
        if let cg = try? g.copyCGImage(at: .zero, actualTime: nil) { return UIImage(cgImage: cg) }
        return nil
    }
}

// MARK: Foto
extension CameraModel: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        guard error == nil, let data = photo.fileDataRepresentation() else {
            toast("Falha ao capturar a foto.")
            return
        }
        let thumb = UIImage(data: data)?.preparingThumbnail(of: CGSize(width: 160, height: 160))
        PHPhotoLibrary.shared().performChanges({
            PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil)
        }) { ok, _ in
            if ok {
                DispatchQueue.main.async { if let t = thumb { self.lastThumbnail = t } }
            } else {
                self.toast("Não foi possível salvar a foto.")
            }
        }
    }
}

// MARK: Vídeo
extension CameraModel: AVCaptureFileOutputRecordingDelegate {
    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL, from connections: [AVCaptureConnection]) {
        DispatchQueue.main.async {
            self.isRecording = true
            self.recordingSeconds = 0
            self.timer?.invalidate()
            self.timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in self.recordingSeconds += 1 }
        }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL, from connections: [AVCaptureConnection], error: Error?) {
        DispatchQueue.main.async {
            self.timer?.invalidate()
            self.timer = nil
            self.isRecording = false
        }
        var success = error == nil
        if let e = error as NSError?, (e.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool) == true { success = true }
        guard success else {
            toast("A gravação falhou.")
            try? FileManager.default.removeItem(at: outputFileURL)
            return
        }
        let thumb = videoThumb(outputFileURL)
        PHPhotoLibrary.shared().performChanges({
            PHAssetCreationRequest.creationRequestForAssetFromVideo(atFileURL: outputFileURL)
        }) { ok, _ in
            try? FileManager.default.removeItem(at: outputFileURL)
            if ok {
                DispatchQueue.main.async { if let t = thumb { self.lastThumbnail = t } }
            } else {
                self.toast("Não foi possível salvar o vídeo.")
            }
        }
    }
}
