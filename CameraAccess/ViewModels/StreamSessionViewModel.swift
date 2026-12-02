/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 * All rights reserved.
 *
 * This source code is licensed under the license found in the
 * LICENSE file in the root directory of this source tree.
 */

//
// StreamSessionViewModel.swift
//
// Core view model demonstrating video streaming from Meta wearable devices using the DAT SDK (v1.1.0).
// Manages DeviceSession + Camera + Stream lifecycle while keeping the TurboMeta UI interface intact.
//

import MWDATCamera
import MWDATCore
import SwiftUI
import os.log

private let logger = Logger(subsystem: "com.smartview.glassai", category: "StreamSession")

enum StreamingStatus {
  case streaming
  case waiting
  case stopped
}

@MainActor
class StreamSessionViewModel: ObservableObject {
  @Published var currentVideoFrame: UIImage?
  @Published var hasReceivedFirstFrame: Bool = false
  @Published var streamingStatus: StreamingStatus = .stopped
  @Published var showError: Bool = false
  @Published var errorMessage: String = ""
  @Published var lastSDKErrorDetail: String = ""
  @Published var hasActiveDevice: Bool = false

  var isStreaming: Bool {
    streamingStatus != .stopped
  }

  func deviceDiagnosticSummary() -> String {
    let reg = String(describing: wearables.registrationState)
    let devList = wearables.devices.map { id -> String in
      if let d = wearables.deviceForIdentifier(id) {
        return "\(d.nameOrId()) [compat: \(String(describing: d.compatibility()))]"
      }
      return "\(id)"
    }
    let devText = devList.isEmpty ? "none" : devList.joined(separator: ", ")
    return "reg=\(reg) | devices=\(devText)"
  }

  // Timer properties
  @Published var activeTimeLimit: StreamTimeLimit = .noLimit
  @Published var remainingTime: TimeInterval = 0

  // Photo capture properties
  @Published var capturedPhoto: UIImage?
  @Published var showPhotoPreview: Bool = false
  @Published var showVisionRecognition: Bool = false
  @Published var showOmniRealtime: Bool = false
  @Published var showLeanEat: Bool = false

  private var timerTask: Task<Void, Never>?

  // DAT SDK v1.1.0 session & camera capability
  private var deviceSession: DeviceSession?
  private var camera: MWDATCamera.Camera?

  // Listener tokens for DeviceSession and Camera.Stream events
  private var sessionStateListenerToken: AnyListenerToken?
  private var sessionErrorListenerToken: AnyListenerToken?
  private var stateListenerToken: AnyListenerToken?
  private var videoFrameListenerToken: AnyListenerToken?
  private var errorListenerToken: AnyListenerToken?
  private var photoDataListenerToken: AnyListenerToken?

  private let wearables: WearablesInterface
  private let deviceSelector: AutoDeviceSelector
  private var deviceMonitorTask: Task<Void, Never>?
  private var isProcessingFrame = false

  init(wearables: WearablesInterface) {
    self.wearables = wearables
    logger.info("🟢 StreamSessionViewModel init (DAT SDK 1.1.0)")
    self.deviceSelector = AutoDeviceSelector(wearables: wearables)

    // Monitor device availability
    deviceMonitorTask = Task { @MainActor [weak self] in
      guard let self else { return }
      for await device in self.deviceSelector.activeDeviceStream() {
        let diag = self.deviceDiagnosticSummary()
        logger.info("📱 Device changed: \(device != nil ? "connected" : "disconnected", privacy: .public) | \(diag, privacy: .public)")
        self.hasActiveDevice = device != nil
      }
    }

    logger.info("🟢 StreamSessionViewModel init complete")
  }

  func handleStartStreaming() async {
    let diag = deviceDiagnosticSummary()
    logger.info("▶️ handleStartStreaming called | \(diag, privacy: .public)")
    lastSDKErrorDetail = ""
    let permission = Permission.camera
    do {
      let status = try await wearables.checkPermissionStatus(permission)
      logger.info("▶️ Permission status: \(String(describing: status), privacy: .public)")
      if status == .granted {
        await startSession()
        return
      }
      let requestStatus = try await wearables.requestPermission(permission)
      logger.info("▶️ Permission request result: \(String(describing: requestStatus), privacy: .public)")
      if requestStatus == .granted {
        await startSession()
        return
      }
      let msg = "Camera permission denied (\(String(describing: requestStatus)))"
      lastSDKErrorDetail = msg
      showError(msg)
    } catch {
      let msg = "Permission error: \(String(describing: error)) | \(error.localizedDescription)"
      logger.error("❌ \(msg, privacy: .public)")
      lastSDKErrorDetail = msg
      showError(msg)
    }
  }

  func startSession() async {
    logger.info("🚀 startSession START")

    // Reset to unlimited time when starting a new stream
    activeTimeLimit = .noLimit
    remainingTime = 0
    stopTimer()
    hasReceivedFirstFrame = false

    // Read preferred video quality from UserDefaults
    let savedQuality = UserDefaults.standard.string(forKey: "video_quality") ?? "medium"
    let resolution: StreamingResolution
    switch savedQuality {
    case "low":
      resolution = .low
    case "high":
      resolution = .high
    default:
      resolution = .medium
    }
    logger.info("🟢 Using video quality: \(savedQuality, privacy: .public) -> \(String(describing: resolution), privacy: .public)")

    do {
      // Step 1: Ensure an active DeviceSession in `.started` state
      let session: DeviceSession
      if let existing = deviceSession, existing.state != .stopped {
        session = existing
        let states = existing.stateStream()
        if existing.state == .paused {
          existing.resume()
        } else if existing.state == .idle {
          try existing.start()
        }
        if existing.state != .started {
          for await state in states {
            logger.info("📡 DeviceSession state: \(String(describing: state), privacy: .public)")
            if state == .started { break }
            if state == .stopped {
              logger.error("❌ DeviceSession stopped before reaching started | lastError=\(self.lastSDKErrorDetail, privacy: .public)")
              clearSessionResources()
              streamingStatus = .stopped
              return
            }
          }
        }
      } else {
        clearSessionResources()
        let newSession = try wearables.createSession(deviceSelector: deviceSelector)
        deviceSession = newSession
        observeSession(newSession)
        // Subscribe to stateStream BEFORE calling start() per DAT SDK 1.1.0 docs
        let states = newSession.stateStream()
        streamingStatus = .waiting
        try newSession.start()
        session = newSession
        if newSession.state != .started {
          for await state in states {
            logger.info("📡 DeviceSession state: \(String(describing: state), privacy: .public)")
            if state == .started { break }
            if state == .stopped {
              logger.error("❌ DeviceSession stopped before reaching started | lastError=\(self.lastSDKErrorDetail, privacy: .public)")
              clearSessionResources()
              streamingStatus = .stopped
              return
            }
          }
        }
      }

      guard deviceSession === session, session.state == .started else {
        logger.warning("⚠️ DeviceSession no longer active after waiting")
        streamingStatus = .stopped
        return
      }

      // Step 2: Attach consolidated Camera capability and start stream
      clearStreamResources()
      let config = StreamConfiguration(
        videoCodec: VideoCodec.raw,
        resolution: resolution,
        frameRate: 24
      )
      guard let newCamera = try session.addCamera(config: config) else {
        let msg = "addCamera returned nil"
        lastSDKErrorDetail = msg
        showError(msg)
        streamingStatus = .stopped
        return
      }

      camera = newCamera
      setupStreamListeners(for: newCamera.stream)
      streamingStatus = .waiting
      logger.info("🚀 Calling camera.stream.start()...")
      newCamera.stream.start()
      logger.info("🚀 startSession END - stream.start() invoked")
    } catch {
      let msg = "startSession catch: \(String(describing: error)) | \(error.localizedDescription)"
      logger.error("❌ \(msg, privacy: .public)")
      lastSDKErrorDetail = msg
      showError(msg)
      streamingStatus = .stopped
    }
  }

  private func observeSession(_ session: DeviceSession) {
    let sessionID = ObjectIdentifier(session)

    sessionStateListenerToken = session.statePublisher.listen { [weak self] state in
      Task { @MainActor [weak self] in
        guard let self, let current = self.deviceSession, ObjectIdentifier(current) == sessionID else { return }
        logger.info("📡 Session state changed: \(String(describing: state), privacy: .public)")
        if state == .stopped {
          self.clearStreamResources()
          self.clearSessionResources()
          self.currentVideoFrame = nil
          self.hasReceivedFirstFrame = false
          self.streamingStatus = .stopped
        }
      }
    }

    sessionErrorListenerToken = session.errorPublisher.listen { [weak self] error in
      Task { @MainActor [weak self] in
        guard let self else { return }
        let msg = "DeviceSessionError: \(String(describing: error)) | \(error.localizedDescription)"
        logger.error("❌ \(msg, privacy: .public)")
        self.lastSDKErrorDetail = msg
        if msg != self.errorMessage {
          self.showError(msg)
        }
      }
    }
  }

  private func setupStreamListeners(for stream: MWDATCamera.Stream) {
    stateListenerToken = stream.statePublisher.listen { [weak self] state in
      Task { @MainActor [weak self] in
        logger.info("📊 Stream state changed: \(String(describing: state), privacy: .public)")
        self?.updateStatusFromState(state)
      }
    }

    videoFrameListenerToken = stream.videoFramePublisher.listen { [weak self] videoFrame in
      Task { @MainActor [weak self] in
        guard let self, !self.isProcessingFrame else { return }
        self.isProcessingFrame = true
        defer { self.isProcessingFrame = false }

        if let image = videoFrame.makeUIImage() {
          self.currentVideoFrame = image
          if !self.hasReceivedFirstFrame {
            logger.info("🎥 First frame received and converted")
            self.hasReceivedFirstFrame = true
          }
        }
      }
    }

    errorListenerToken = stream.errorPublisher.listen { [weak self] error in
      Task { @MainActor [weak self] in
        guard let self else { return }
        let newErrorMessage = "StreamError: \(String(describing: error)) | \(self.formatStreamingError(error))"
        logger.error("❌ \(newErrorMessage, privacy: .public)")
        self.lastSDKErrorDetail = newErrorMessage
        if newErrorMessage != self.errorMessage {
          self.showError(newErrorMessage)
        }
      }
    }

    photoDataListenerToken = stream.photoDataPublisher.listen { [weak self] photoData in
      Task { @MainActor [weak self] in
        guard let self else { return }
        logger.info("📸 Photo captured - size: \(photoData.data.count) bytes")
        if let uiImage = UIImage(data: photoData.data) {
          self.capturedPhoto = uiImage
          self.showPhotoPreview = true
        }
      }
    }
  }

  private func clearStreamResources() {
    stateListenerToken = nil
    videoFrameListenerToken = nil
    errorListenerToken = nil
    photoDataListenerToken = nil
    camera?.stop()
    camera = nil
  }

  private func clearSessionResources() {
    sessionStateListenerToken = nil
    sessionErrorListenerToken = nil
    deviceSession = nil
  }

  private func showError(_ message: String) {
    errorMessage = message
    showError = true
  }

  func stopSession() async {
    logger.info("⏹️ stopSession START")
    stopTimer()
    clearStreamResources()
    deviceSession?.stop()
    clearSessionResources()
    currentVideoFrame = nil
    hasReceivedFirstFrame = false
    streamingStatus = .stopped
    logger.info("⏹️ stopSession END")
  }

  func dismissError() {
    showError = false
    errorMessage = ""
  }

  func setTimeLimit(_ limit: StreamTimeLimit) {
    activeTimeLimit = limit
    remainingTime = limit.durationInSeconds ?? 0

    if limit.isTimeLimited {
      startTimer()
    } else {
      stopTimer()
    }
  }

  func capturePhoto() {
    guard let stream = camera?.stream else {
      logger.warning("⚠️ capturePhoto called with no active camera stream")
      return
    }
    let ok = stream.capturePhoto(format: .jpeg)
    if !ok {
      logger.error("❌ capturePhoto returned false")
    }
  }

  func dismissPhotoPreview() {
    showPhotoPreview = false
    capturedPhoto = nil
  }

  private func startTimer() {
    stopTimer()
    timerTask = Task { @MainActor [weak self] in
      while let self, remainingTime > 0 {
        try? await Task.sleep(nanoseconds: NSEC_PER_SEC)
        guard !Task.isCancelled else { break }
        remainingTime -= 1
      }
      if let self, !Task.isCancelled {
        await stopSession()
      }
    }
  }

  private func stopTimer() {
    timerTask?.cancel()
    timerTask = nil
  }

  private func updateStatusFromState(_ state: StreamState) {
    logger.info("📊 updateStatusFromState: \(String(describing: state)) -> streamingStatus update")
    switch state {
    case .stopped:
      logger.info("📊 State is STOPPED - clearing frame")
      clearStreamResources()
      currentVideoFrame = nil
      hasReceivedFirstFrame = false
      streamingStatus = .stopped
    case .waitingForDevice, .starting, .stopping, .paused:
      logger.info("📊 State is WAITING (\(String(describing: state)))")
      streamingStatus = .waiting
    case .streaming:
      logger.info("📊 State is STREAMING ✅")
      streamingStatus = .streaming
    @unknown default:
      streamingStatus = .waiting
    }
  }

  private func formatStreamingError(_ error: StreamError) -> String {
    return error.localizedDescription
  }

  /// Full cleanup of all resources - call when ViewModel is no longer needed
  func cleanup() async {
    logger.info("🔴 cleanup START")
    stopTimer()
    deviceMonitorTask?.cancel()
    deviceMonitorTask = nil
    clearStreamResources()
    deviceSession?.stop()
    clearSessionResources()
    currentVideoFrame = nil
    hasReceivedFirstFrame = false
    streamingStatus = .stopped
    logger.info("🔴 cleanup END")
  }
}
