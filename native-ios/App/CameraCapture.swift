import AVFoundation
import Foundation

/// Configuration, metadata callbacks, start, stop and interruptions share ONE queue.
final class CameraCapture: NSObject, QRCodeCapture, AVCaptureMetadataOutputObjectsDelegate {
 private let capture = AVCaptureSession(),queue = DispatchQueue(label:"SignalPay.camera.session")
 var session: AVCaptureSession? {capture}
 var onCode: ((String) -> Void)?,onError: ((String) -> Void)?,onStatus: ((String) -> Void)?
 private var terminal = false,configured = false,resetRetried = false
 private var output: AVCaptureMetadataOutput?
 private var observers: [NSObjectProtocol] = []
 func authorize(_ completion: @escaping (Bool) -> Void) {
  switch AVCaptureDevice.authorizationStatus(for:.video) {
  case .authorized: completion(true)
  case .notDetermined: AVCaptureDevice.requestAccess(for:.video,completionHandler:completion)
  default: completion(false)
  }
 }
 func start() {
  queue.async { [self] in
   guard !terminal,!configured else {return}
   do {
    guard let device = AVCaptureDevice.default(.builtInWideAngleCamera,for:.video,position:.back) ?? AVCaptureDevice.default(for:.video) else {throw CaptureFailure.unavailable}
    let input = try AVCaptureDeviceInput(device:device),metadata = AVCaptureMetadataOutput()
    capture.beginConfiguration()
    do {
     defer {capture.commitConfiguration()}
     if capture.canSetSessionPreset(.hd1280x720) {capture.sessionPreset = .hd1280x720}
     guard capture.canAddInput(input) else {throw CaptureFailure.unavailable};capture.addInput(input)
     guard capture.canAddOutput(metadata) else {throw CaptureFailure.unavailable};capture.addOutput(metadata)
     guard metadata.availableMetadataObjectTypes.contains(.qr) else {throw CaptureFailure.unsupported}
     metadata.setMetadataObjectsDelegate(self,queue:queue);metadata.metadataObjectTypes = [.qr];output = metadata
     do {
      try device.lockForConfiguration();defer {device.unlockForConfiguration()}
      if device.isFocusModeSupported(.continuousAutoFocus) {device.focusMode = .continuousAutoFocus}
      if device.isExposureModeSupported(.continuousAutoExposure) {device.exposureMode = .continuousAutoExposure}
     } catch { /* Optional focus/exposure tuning must not prevent QR scanning. */ }
    }
    configured = true;observe();run()
   } catch {fail("Camera could not start or QR capture is unavailable. Check camera access, close other camera apps, then retry or upload a QR image.")}
  }
 }
 private func run() {
  dispatchPrecondition(condition:.onQueue(queue));guard !terminal else {return}
  capture.startRunning()
  if capture.isRunning {status("Point the back camera at the complete QR and its white border. Decoding needs no internet.")}
  else {fail("Camera did not start. Close other camera apps and retry. No payment was sent.")}
 }
 private func observe() {
  let center = NotificationCenter.default
  observers.append(center.addObserver(forName:AVCaptureSession.runtimeErrorNotification,object:capture,queue:nil) { [weak self] note in
   let code = (note.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.code
   self?.queue.async { [weak self] in
    guard let self,!self.terminal else {return}
    if code == AVError.mediaServicesWereReset.rawValue,!self.resetRetried {
     self.resetRetried = true;self.status("Camera service restarted. Restoring the scanner…");self.run()
    } else {self.fail("iPhone camera service stopped unexpectedly. Reopen the scanner or upload a QR image. No payment was sent.")}
   }
  })
  observers.append(center.addObserver(forName:AVCaptureSession.wasInterruptedNotification,object:capture,queue:nil) { [weak self] _ in
   self?.queue.async { [weak self] in guard let self,!self.terminal else {return};self.status("Camera paused by iOS or another app. Return to SignalPay; cancel and retry if it remains paused.") }
  })
  observers.append(center.addObserver(forName:AVCaptureSession.interruptionEndedNotification,object:capture,queue:nil) { [weak self] _ in
   self?.queue.async { [weak self] in guard let self,!self.terminal else {return};if !self.capture.isRunning {self.run()} else {self.status("Camera ready. Scan the receiver's QR.")} }
  })
 }
 func metadataOutput(_ output: AVCaptureMetadataOutput,didOutput objects:[AVMetadataObject],from connection:AVCaptureConnection) {
  dispatchPrecondition(condition:.onQueue(queue));guard !terminal else {return}
  guard let text = objects.compactMap({$0 as? AVMetadataMachineReadableCodeObject}).first(where:{$0.type == .qr && !($0.stringValue ?? "").isEmpty})?.stringValue else {return}
  // Stop accepting frames before hopping queues; one QR produces one terminal event.
  terminal = true;teardown()
  DispatchQueue.main.async { [weak self] in self?.onCode?(text) }
 }
 func stop(_ completion: @escaping () -> Void) {
  queue.async { [self] in terminal = true;teardown();DispatchQueue.main.async(execute:completion) }
 }
 private func teardown() {
  dispatchPrecondition(condition:.onQueue(queue))
  output?.setMetadataObjectsDelegate(nil,queue:nil)
  if capture.isRunning {capture.stopRunning()}
  observers.forEach {NotificationCenter.default.removeObserver($0)};observers = []
 }
 private func status(_ text: String) {DispatchQueue.main.async { [weak self] in self?.onStatus?(text) }}
 private func fail(_ text: String) {guard !terminal else {return};terminal = true;teardown();DispatchQueue.main.async { [weak self] in self?.onError?(text) }}
 private enum CaptureFailure: Error {case unavailable,unsupported}
}
