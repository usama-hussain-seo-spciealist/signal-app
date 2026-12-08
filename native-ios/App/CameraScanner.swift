import UIKit
import AVFoundation

/// Capture hardware is injectable for lifecycle tests; production always uses AVFoundation.
protocol QRCodeCapture: AnyObject {
 var session: AVCaptureSession? { get }
 var onCode: ((String) -> Void)? { get set }
 var onError: ((String) -> Void)? { get set }
 var onStatus: ((String) -> Void)? { get set }
 func authorize(_ completion: @escaping (Bool) -> Void)
 func start()
 func stop(_ completion: @escaping () -> Void)
}

final class CameraScanner: UIViewController {
 var onResult: ((String?, String?) -> Void)?
 private let capture: QRCodeCapture
 private var preview: AVCaptureVideoPreviewLayer?
 private let statusLabel = UILabel()
 private var started = false, finished = false, stopped = false
 private var stopCallbacks: [() -> Void] = []
 init(capture: QRCodeCapture = CameraCapture()) { self.capture = capture; super.init(nibName:nil,bundle:nil) }
 required init?(coder: NSCoder) { fatalError("init(coder:) unsupported") }
 override func viewDidLoad() {
  super.viewDidLoad();view.backgroundColor = .black
  let cancel = UIButton(type:.system);cancel.setTitle("Cancel scan",for:.normal);cancel.tintColor = .white;cancel.translatesAutoresizingMaskIntoConstraints = false
  cancel.addTarget(self,action:#selector(cancelScan),for:.touchUpInside);view.addSubview(cancel)
  statusLabel.text = "Opening camera…";statusLabel.textColor = .white;statusLabel.backgroundColor = UIColor.black.withAlphaComponent(0.7)
  statusLabel.numberOfLines = 0;statusLabel.textAlignment = .center;statusLabel.translatesAutoresizingMaskIntoConstraints = false
  statusLabel.accessibilityIdentifier = "nativeCameraStatus";view.addSubview(statusLabel)
  NSLayoutConstraint.activate([cancel.topAnchor.constraint(equalTo:view.safeAreaLayoutGuide.topAnchor,constant:12),cancel.trailingAnchor.constraint(equalTo:view.trailingAnchor,constant:-20),statusLabel.leadingAnchor.constraint(equalTo:view.leadingAnchor,constant:16),statusLabel.trailingAnchor.constraint(equalTo:view.trailingAnchor,constant:-16),statusLabel.bottomAnchor.constraint(equalTo:view.safeAreaLayoutGuide.bottomAnchor,constant:-20)])
  if let session = capture.session {
   let layer = AVCaptureVideoPreviewLayer(session:session);layer.videoGravity = .resizeAspectFill;view.layer.insertSublayer(layer,at:0);preview = layer
  }
  capture.onCode = { [weak self] in self?.receive($0) }
  capture.onError = { [weak self] in self?.finish(nil,$0) }
  capture.onStatus = { [weak self] in guard let self,!self.finished else {return};self.statusLabel.text = $0 }
 }
 override func viewDidAppear(_ animated: Bool) {
  super.viewDidAppear(animated)
  guard !started,!finished else {return};started = true
  // Do not complete/dismiss a scan from viewDidLoad while UIKit is presenting it.
  capture.authorize { [weak self] allowed in
   DispatchQueue.main.async {
    guard let self,!self.finished else {return}
    if allowed {self.capture.start()} else {self.finish(nil,"Camera access denied. Enable SignalPay camera access in iPhone Settings, then retry or upload a QR image.")}
   }
  }
 }
 override func viewDidLayoutSubviews() {super.viewDidLayoutSubviews();preview?.frame = view.bounds}
 override func viewDidDisappear(_ animated: Bool) {super.viewDidDisappear(animated);if !finished {finish(nil,"Camera closed. Retry scanning; no payment was sent.")}}
 private func receive(_ text: String) {
  dispatchPrecondition(condition:.onQueue(.main))
  guard !text.isEmpty else {return}
  guard text.utf8.count <= 8192 else {finish(nil,"QR is too large. Use a current SignalPay account QR.");return}
  finish(text,nil)
 }
 @objc private func cancelScan() {finish(nil,nil)}
 /// Completion runs only after capture stop has finished. Never release a live session.
 func stop(completion: @escaping () -> Void = {}) {
  dispatchPrecondition(condition:.onQueue(.main))
  if stopped {completion();return}
  stopCallbacks.append(completion)
  guard !finished else {return};finished = true;onResult = nil
  stopCapture()
 }
 private func stopCapture() {
  capture.stop { [self] in
   dispatchPrecondition(condition:.onQueue(.main))
   capture.onCode = nil;capture.onError = nil;capture.onStatus = nil;preview?.session = nil;stopped = true
   let callbacks = stopCallbacks;stopCallbacks = [];callbacks.forEach {$0()}
  }
 }
 private func finish(_ value: String?, _ error: String?) {
  dispatchPrecondition(condition:.onQueue(.main))
  guard !finished else {return}
  let callback = onResult;onResult = nil;finished = true
  stopCallbacks.append {callback?(value,error)};stopCapture()
 }
}
