import XCTest
import WebKit
import CoreImage
import AVFoundation
@testable import SignalPay

/// Real UIKit/WKWebView presentation + QR image decoding; capture device is FAKE.
/// These tests cannot verify a physical camera, Bluetooth radio or airplane mode.
@MainActor final class CameraFlowTests: XCTestCase {
 private var windows: [UIWindow] = []
 private var captures: [ControlledCapture] = []
 private func js(_ h: WalletController,_ body: String) async throws -> Any? {
  try await withCheckedThrowingContinuation { (c: CheckedContinuation<Any?,Error>) in SPCallAsyncJavaScript(h.webView,body) {value,error in if let error {c.resume(throwing:error)} else {c.resume(returning:value)}} }
 }
 private func equalJS<T: Equatable>(_ h: WalletController,_ body: String,_ expected: T) async throws {let value = try await js(h,body) as? T;XCTAssertEqual(value,expected)}
 private func until(_ condition: @escaping () -> Bool) async throws {
  for _ in 0..<150 {if condition() {return};try await Task.sleep(nanoseconds:100_000_000)}
  XCTFail("Native camera lifecycle timed out");throw Failure.timeout
 }
 private func waitJS(_ h: WalletController,_ expression: String) async throws {
  for _ in 0..<150 {if try await js(h,"return Boolean(\(expression))") as? Bool == true {return};try await Task.sleep(nanoseconds:100_000_000)}
  let body = try? await js(h,"return document.body.innerText")
  XCTFail("Web camera wait timed out: \(expression); \(body ?? "no body")");throw Failure.timeout
 }
 private func host(style: UIModalPresentationStyle = .overFullScreen, factory: (() -> ControlledCapture)? = nil) async throws -> WalletController {
  let h = WalletController(dataStore:.nonPersistent(),cameraFactory:{ [weak self] in
   let capture = factory?() ?? ControlledCapture();self?.captures.append(capture);return CameraScanner(capture:capture)
  },cameraStyle:style)
  let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap {$0 as? UIWindowScene}.first)
  let w = UIWindow(windowScene:scene);w.rootViewController = h;windows.append(w);w.makeKeyAndVisible()
  try await waitJS(h,"typeof vault!=='undefined' && vault && document.getElementById('authScreen') && !document.getElementById('authScreen').hidden")
  _ = try await js(h,"document.getElementById('registerName').value='Usama';document.getElementById('registerMobile').value='+923001119900';document.getElementById('registerPin').value='58271496';document.getElementById('confirmPin').value='58271496';document.getElementById('registerForm').requestSubmit();return true")
  try await waitJS(h,"!document.getElementById('appContent').hidden")
  _ = try await js(h,"window.cameraResults=[];const receive=SignalCamera.onmessage;SignalCamera.onmessage=e=>{cameraResults.push(JSON.parse(e.data));receive(e);};window.cameraVisibility=[];document.addEventListener('visibilitychange',()=>cameraVisibility.push(document.visibilityState));view('send');return true")
  return h
 }
 private func close() {for w in windows {(w.rootViewController as? WalletController)?.lockForBackground();w.isHidden = true;w.rootViewController = nil};captures.forEach {$0.completeStop()};windows = [];captures = []}
 private func begin(_ h: WalletController,automatic: Bool = false) async throws -> ControlledCapture {
  let count = captures.count
  let button = automatic ? "navScan" : "startCamera"
  _ = try await js(h,"if(document.getElementById('amountDialog').open)document.getElementById('amountDialog').close();document.getElementById('\(button)').click();return true")
  try await until {self.captures.count > count}
  let c = try XCTUnwrap(captures.last)
  try await until {c.started > 0 || c.authorizeCallback != nil || c.stops > 0}
  return c
 }
 private func wallet(_ h: WalletController) async throws -> String {try await js(h,"return JSON.stringify(await store.read())") as! String}
 private func decode(_ name: String) throws -> String {
  let root = try XCTUnwrap(BundleServer.resourceRoot),url = root.appendingPathComponent("test-qrs/"+name+".png")
  let image = try XCTUnwrap(CIImage(contentsOf:url))
  let detector = try XCTUnwrap(CIDetector(ofType:CIDetectorTypeQRCode,context:CIContext(options:[.useSoftwareRenderer:true]),options:[CIDetectorAccuracy:CIDetectorAccuracyHigh]))
  let raw = try XCTUnwrap((detector.features(in:image).first as? CIQRCodeFeature)?.messageString)
  if name.hasPrefix("account-") {
   let data = try Data(contentsOf:root.appendingPathComponent("test-qrs/account-payloads.json"))
   let json = try XCTUnwrap(JSONSerialization.jsonObject(with:data) as? [String:Any])
   let packets = try XCTUnwrap(json["packets"] as? [[String:Any]])
   XCTAssertEqual(raw,packets.first(where:{$0["name"] as? String == name})?["raw"] as? String)
  } else {XCTAssertEqual(raw,"SIGNALPAY-TEST-123")}
  return raw
 }
 func testLegacyFullScreenReproducesVisibilityStopWithoutCameraHardware() async throws {
  defer {close()};let h = try await host(style:.fullScreen)
  _ = try await begin(h,automatic:true)
  try await until {h.presentedViewController == nil && (self.captures.last?.stops ?? 0) > 0}
  let evidence = try await js(h,"return JSON.stringify({events:cameraVisibility,results:cameraResults.length,status:document.getElementById('scanStatus').textContent})") as! String
  print("CAMERA_LEGACY_REPRO "+evidence)
  XCTAssertTrue(evidence.contains("hidden"),"Legacy fullScreen must reproduce the real WebKit hidden→stop path")
 }
 func testOverlayKeepsWebWalletVisibleAndDeliversDecodedAndroidAccount() async throws {
  defer {close()};let h = try await host(),before = try await wallet(h),capture = try await begin(h,automatic:true)
  XCTAssertNotNil(h.webView.window);XCTAssertEqual(h.presentedViewController?.modalPresentationStyle,.overFullScreen)
  try await equalJS(h,"return document.hidden",false)
  let raw = try decode("account-receiver");capture.onCode?(raw)
  try await until {h.presentedViewController == nil}
  try await waitJS(h,"document.getElementById('amountDialog').open")
  try await equalJS(h,"return document.getElementById('decodedData').textContent",raw)
  try await equalJS(h,"return cameraResults.filter(e=>e.type==='result').length",1)
  let after = try await wallet(h);XCTAssertEqual(after,before,"Scanning alone must not debit, credit or create a transaction")
 }
 func testRepeatedScansReopenAndDuplicateFramesDeliverOnceWithoutNetwork() async throws {
  defer {close()};let h = try await host(),before = try await wallet(h)
  let raws = try [decode("account-receiver"),decode("account-sender"),decode("simple")]
  // Block remote HTTP(S) attempts in the page; all QR fixtures and decoding are local.
  _ = try await js(h,"window.remoteCameraRequests=0;const request=window.fetch;window.fetch=(url,...args)=>{if(new URL(url,location.href).origin!==location.origin){remoteCameraRequests++;return Promise.reject(Error('TEST OFFLINE'));}return request(url,...args);};return true")
  for i in 0..<6 {
   let c = try await begin(h),raw = raws[i%raws.count]
   c.onCode?(raw);c.onCode?(raw)
   try await until {h.presentedViewController == nil}
   try await waitJS(h,"cameraResults.filter(e=>e.type==='result').length===\(i+1)")
   try await equalJS(h,"return document.getElementById('decodedData').textContent",raw)
  }
  try await equalJS(h,"return remoteCameraRequests",0)
  let after = try await wallet(h);XCTAssertEqual(after,before)
 }
 func testPermissionDeniedAndLateGrantDoNotRestartCancelledScanner() async throws {
  defer {close()};var index = 0
  let h = try await host(factory:{index += 1;let c = ControlledCapture();c.authorization = index == 1 ? false : nil;return c})
  _ = try await begin(h)
  try await until {h.presentedViewController == nil}
  try await waitJS(h,"document.getElementById('scanStatus').textContent.includes('denied')")
  let c = try await begin(h)
  _ = try await js(h,"camera.stop();return true")
  try await until {h.presentedViewController == nil}
  c.authorizeCallback?(true);try await Task.sleep(nanoseconds:100_000_000)
  XCTAssertEqual(c.started,0)
  try await equalJS(h,"return cameraResults.filter(e=>e.type==='result').length",0)
 }
 func testStopCompletesBeforeDeliveryAndRapidReopenUsesLastRequest() async throws {
  defer {close()};let h = try await host(),c = try await begin(h);c.holdStop = true
  c.onCode?("SIGNALPAY-TEST-123")
  XCTAssertNotNil(h.presentedViewController)
  try await equalJS(h,"return cameraResults.length",0)
  c.completeStop();try await until {h.presentedViewController == nil}
  try await waitJS(h,"cameraResults.length===1")
  _ = try await js(h,"for(let i=0;i<8;i++)camera.start();return true")
  try await until {(self.captures.last?.started ?? 0) > 0 && h.presentedViewController is CameraScanner}
  try await Task.sleep(nanoseconds:1_200_000_000)
  let last = try XCTUnwrap(captures.last);last.onCode?("SIGNALPAY-TEST-123")
  try await until {h.presentedViewController == nil}
  try await waitJS(h,"cameraResults.filter(e=>e.type==='result').length===2")
 }
 func testInterruptionStatusAndBackgroundNeverDeliverStaleQR() async throws {
  defer {close()};let h = try await host(),c = try await begin(h)
  c.onStatus?("Camera paused by iOS. Retry if needed.")
  XCTAssertNotNil(h.presentedViewController)
  let oldCallback = c.onCode
  h.lockForBackground();try await until {h.presentedViewController == nil}
  oldCallback?("SIGNALPAY-TEST-123")
  h.becameActive();try await waitJS(h,"document.getElementById('appContent').hidden")
  try await equalJS(h,"return cameraResults.filter(e=>e.type==='result').length",0)
 }
 private enum Failure: Error {case timeout}
}

/// No sensor/permission emulation is represented as actual AVFoundation hardware.
private final class ControlledCapture: QRCodeCapture {
 var session: AVCaptureSession? {nil}
 var onCode: ((String) -> Void)?,onError: ((String) -> Void)?,onStatus: ((String) -> Void)?
 var authorization: Bool? = true,authorizeCallback: ((Bool) -> Void)?
 var started = 0,stops = 0,holdStop = false
 private var stopsPending: [() -> Void] = []
 func authorize(_ completion: @escaping (Bool) -> Void) {if let authorization {completion(authorization)} else {authorizeCallback = completion}}
 func start() {started += 1;onStatus?("TEST capture running; no physical camera")}
 func stop(_ completion: @escaping () -> Void) {stops += 1;if holdStop {stopsPending.append(completion)} else {DispatchQueue.main.async(execute:completion)}}
 func completeStop() {holdStop = false;let pending = stopsPending;stopsPending = [];pending.forEach {$0()}}
}
