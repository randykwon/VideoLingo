import AppKit
import CoreVideo
import Darwin
import Foundation
import OpenGL.GL3
import QuartzCore
import SwiftUI
import VideoLingoCore

// MARK: - Dynamic libmpv C ABI Loader (arm64 / x86_64 빌드 호환 · 런타임 로드)

/// 런타임에 `libmpv.2.dylib`(앱 번들 또는 Homebrew)를 동적 로드합니다.
/// Universal 빌드(arm64+x86_64)에서 링크 오류 없이 macOS 네이티브 리얼 코덱 엔진을 제공합니다.
final class MPVLibrary: @unchecked Sendable {
    static let shared: MPVLibrary? = MPVLibrary()

    static var isAvailable: Bool { shared != nil }

    static func librarySearchPaths() -> [String] {
        var paths: [String] = []
        if let frameworks = Bundle.main.privateFrameworksURL {
            paths.append(frameworks.appending(path: "libmpv.2.dylib").path)
            paths.append(frameworks.appending(path: "libmpv.dylib").path)
        }
        if let resources = Bundle.main.resourceURL {
            paths.append(resources.appending(path: "ManagedRuntime/libmpv.2.dylib").path)
        }
        paths += [
            "/opt/homebrew/lib/libmpv.2.dylib",
            "/opt/homebrew/opt/mpv/lib/libmpv.2.dylib",
            "/usr/local/lib/libmpv.2.dylib",
            "/usr/local/opt/mpv/lib/libmpv.2.dylib"
        ]
        return paths
    }

    typealias MPVHandle = OpaquePointer
    typealias MPVRenderContext = OpaquePointer

    typealias FnCreate = @convention(c) () -> MPVHandle?
    typealias FnInitialize = @convention(c) (MPVHandle?) -> Int32
    typealias FnTerminateDestroy = @convention(c) (MPVHandle?) -> Void
    typealias FnSetOptionString = @convention(c) (MPVHandle?, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32
    typealias FnSetPropertyString = @convention(c) (MPVHandle?, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32
    typealias FnSetProperty = @convention(c) (MPVHandle?, UnsafePointer<CChar>?, Int32, UnsafeMutableRawPointer?) -> Int32
    typealias FnGetProperty = @convention(c) (MPVHandle?, UnsafePointer<CChar>?, Int32, UnsafeMutableRawPointer?) -> Int32
    typealias FnCommand = @convention(c) (MPVHandle?, UnsafeMutablePointer<UnsafePointer<CChar>?>?) -> Int32
    typealias FnCommandAsync = @convention(c) (MPVHandle?, UInt64, UnsafeMutablePointer<UnsafePointer<CChar>?>?) -> Int32
    typealias FnObserveProperty = @convention(c) (MPVHandle?, UInt64, UnsafePointer<CChar>?, Int32) -> Int32
    typealias FnSetWakeupCallback = @convention(c) (MPVHandle?, (@convention(c) (UnsafeMutableRawPointer?) -> Void)?, UnsafeMutableRawPointer?) -> Void
    typealias FnWaitEvent = @convention(c) (MPVHandle?, Double) -> UnsafeRawPointer?

    typealias FnRenderContextCreate = @convention(c) (UnsafeMutablePointer<MPVRenderContext?>?, MPVHandle?, UnsafeMutableRawPointer?) -> Int32
    typealias FnRenderContextSetUpdateCallback = @convention(c) (MPVRenderContext?, (@convention(c) (UnsafeMutableRawPointer?) -> Void)?, UnsafeMutableRawPointer?) -> Void
    typealias FnRenderContextUpdate = @convention(c) (MPVRenderContext?) -> UInt64
    typealias FnRenderContextRender = @convention(c) (MPVRenderContext?, UnsafeMutableRawPointer?) -> Int32
    typealias FnRenderContextReportSwap = @convention(c) (MPVRenderContext?) -> Void
    typealias FnRenderContextFree = @convention(c) (MPVRenderContext?) -> Void

    let dylibHandle: UnsafeMutableRawPointer
    let openGLHandle: UnsafeMutableRawPointer
    let loadedPath: String

    let mpv_create: FnCreate
    let mpv_initialize: FnInitialize
    let mpv_terminate_destroy: FnTerminateDestroy
    let mpv_set_option_string: FnSetOptionString
    let mpv_set_property_string: FnSetPropertyString
    let mpv_set_property: FnSetProperty
    let mpv_get_property: FnGetProperty
    let mpv_command: FnCommand
    let mpv_command_async: FnCommandAsync
    let mpv_observe_property: FnObserveProperty
    let mpv_set_wakeup_callback: FnSetWakeupCallback
    let mpv_wait_event: FnWaitEvent

    let mpv_render_context_create: FnRenderContextCreate
    let mpv_render_context_set_update_callback: FnRenderContextSetUpdateCallback
    let mpv_render_context_update: FnRenderContextUpdate
    let mpv_render_context_render: FnRenderContextRender
    let mpv_render_context_report_swap: FnRenderContextReportSwap
    let mpv_render_context_free: FnRenderContextFree

    // mpv/client.h enum constants (verified against mpv 0.42.0 headers)
    static let formatNone: Int32 = 0
    static let formatString: Int32 = 1
    static let formatFlag: Int32 = 3
    static let formatInt64: Int32 = 4
    static let formatDouble: Int32 = 5

    static let eventNone: Int32 = 0
    static let eventShutdown: Int32 = 1
    static let eventEndFile: Int32 = 7
    static let eventFileLoaded: Int32 = 8
    static let eventPropertyChange: Int32 = 22

    // mpv/render.h enum constants (verified against mpv 0.42.0 headers)
    static let renderParamInvalid: Int32 = 0
    static let renderParamAPIType: Int32 = 1
    static let renderParamOpenGLInitParams: Int32 = 2
    static let renderParamOpenGLFBO: Int32 = 3
    static let renderParamFlipY: Int32 = 4

    private init?() {
        var foundHandle: UnsafeMutableRawPointer?
        var foundPath = ""
        for path in Self.librarySearchPaths() {
            guard FileManager.default.fileExists(atPath: path) else { continue }
            if let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL) {
                foundHandle = handle
                foundPath = path
                break
            }
        }
        guard let handle = foundHandle else { return nil }
        guard let glHandle = dlopen("/System/Library/Frameworks/OpenGL.framework/OpenGL", RTLD_LAZY | RTLD_LOCAL) else {
            dlclose(handle)
            return nil
        }

        func sym<T>(_ name: String) -> T? {
            guard let ptr = dlsym(handle, name) else { return nil }
            return unsafeBitCast(ptr, to: T.self)
        }

        guard
            let cCreate: FnCreate = sym("mpv_create"),
            let cInit: FnInitialize = sym("mpv_initialize"),
            let cTerm: FnTerminateDestroy = sym("mpv_terminate_destroy"),
            let cSetOpt: FnSetOptionString = sym("mpv_set_option_string"),
            let cSetPropStr: FnSetPropertyString = sym("mpv_set_property_string"),
            let cSetProp: FnSetProperty = sym("mpv_set_property"),
            let cGetProp: FnGetProperty = sym("mpv_get_property"),
            let cCmd: FnCommand = sym("mpv_command"),
            let cCmdAsync: FnCommandAsync = sym("mpv_command_async"),
            let cObserve: FnObserveProperty = sym("mpv_observe_property"),
            let cWakeup: FnSetWakeupCallback = sym("mpv_set_wakeup_callback"),
            let cWait: FnWaitEvent = sym("mpv_wait_event"),
            let cRenderCreate: FnRenderContextCreate = sym("mpv_render_context_create"),
            let cRenderSetCB: FnRenderContextSetUpdateCallback = sym("mpv_render_context_set_update_callback"),
            let cRenderUpdate: FnRenderContextUpdate = sym("mpv_render_context_update"),
            let cRenderRender: FnRenderContextRender = sym("mpv_render_context_render"),
            let cRenderSwap: FnRenderContextReportSwap = sym("mpv_render_context_report_swap"),
            let cRenderFree: FnRenderContextFree = sym("mpv_render_context_free")
        else {
            dlclose(glHandle)
            dlclose(handle)
            return nil
        }

        self.dylibHandle = handle
        self.openGLHandle = glHandle
        self.loadedPath = foundPath
        self.mpv_create = cCreate
        self.mpv_initialize = cInit
        self.mpv_terminate_destroy = cTerm
        self.mpv_set_option_string = cSetOpt
        self.mpv_set_property_string = cSetPropStr
        self.mpv_set_property = cSetProp
        self.mpv_get_property = cGetProp
        self.mpv_command = cCmd
        self.mpv_command_async = cCmdAsync
        self.mpv_observe_property = cObserve
        self.mpv_set_wakeup_callback = cWakeup
        self.mpv_wait_event = cWait
        self.mpv_render_context_create = cRenderCreate
        self.mpv_render_context_set_update_callback = cRenderSetCB
        self.mpv_render_context_update = cRenderUpdate
        self.mpv_render_context_render = cRenderRender
        self.mpv_render_context_report_swap = cRenderSwap
        self.mpv_render_context_free = cRenderFree
    }
}

// MARK: - C Callback Bridges

private func mpvGetOpenGLProcAddress(_ ctx: UnsafeMutableRawPointer?, _ name: UnsafePointer<CChar>?) -> UnsafeMutableRawPointer? {
    guard let ctx, let name else { return nil }
    return dlsym(ctx, name)
}

private func mpvRenderUpdateTrampoline(_ ctx: UnsafeMutableRawPointer?) {
    guard let ctx else { return }
    let engine = Unmanaged<MPVPlayerEngine>.fromOpaque(ctx).takeUnretainedValue()
    engine.notifyFrameNeedsDisplay()
}

private func mpvWakeupTrampoline(_ ctx: UnsafeMutableRawPointer?) {
    guard let ctx else { return }
    let engine = Unmanaged<MPVPlayerEngine>.fromOpaque(ctx).takeUnretainedValue()
    engine.scheduleEventDrain()
}

// MARK: - MPV Player Engine (Hardware VideoToolbox + Real FFmpeg Codecs)

/// `libmpv` 기반 네이티브 리얼 코덱 플레이어 엔진입니다.
/// HEVC `hev1` 10-bit · MKV · WebM · VP9 · AV1 · 10-bit H.264 · 인터레이스 · B-프레임 손상 영상을
/// 재인코딩 없이 원본 화질 그대로 Apple Silicon VideoToolbox 하드웨어 디코딩으로 재생합니다.
final class MPVPlayerEngine: @unchecked Sendable {
    private let lib: MPVLibrary
    private let stateLock = NSLock()
    private let eventQueue = DispatchQueue(label: "com.vvv.VideoLingo.MPVEventQueue", qos: .userInteractive)
    private let commandQueue = DispatchQueue(label: "com.vvv.VideoLingo.MPVCommandQueue", qos: .userInteractive)

    private var handle: MPVLibrary.MPVHandle?
    private var renderContext: MPVLibrary.MPVRenderContext?
    private weak var attachedLayer: MPVOpenGLLayer?

    private var isShuttingDown = false
    private var pendingSeekVersion: UInt64 = 0
    private var pendingURL: URL?
    private var pendingStartTime: TimeInterval = 0
    private var pendingAutoPlay: Bool = true
    private var currentVolume: Double = 0
    private var currentSpeed: Double = 1.0
    private var lastObservedTime: TimeInterval = 0
    private var lastObservedDuration: TimeInterval = 0
    private var lastObservedPlaying: Bool = false
    private var lastObservedEOF: Bool = false
    private var lastNotifiedTimeWall: TimeInterval = 0
    /// 파일을 한 번이라도 연 뒤인지. 그 뒤로는 화면이 잠시 없어도 다음 컷의 파일을 바로 엽니다.
    private var hasDispatchedLoad = false

    /// 메인 스레드에서 호출되는 상태 콜백 (currentTime, duration, isPlaying).
    var onStateChange: (@MainActor @Sendable (TimeInterval, TimeInterval, Bool) -> Void)?

    private static let observeTimePos: UInt64 = 1
    private static let observeDuration: UInt64 = 2
    private static let observePause: UInt64 = 3
    private static let observeEOFReached: UInt64 = 4

    let displayDriven: Bool
    private var stateDeliveryPending = false
    var reachedEnd: Bool { stateLock.withLock { lastObservedEOF } }
    #if DEBUG
    private var drawnFrames = 0
    var renderedFrameCount: Int { stateLock.withLock { drawnFrames } }
    private var dispatchedLoads = 0
    var loadCount: Int { stateLock.withLock { dispatchedLoads } }
    #endif

    init?(displayDriven: Bool = false) {
        self.displayDriven = displayDriven
        guard let lib = MPVLibrary.shared else { return nil }
        self.lib = lib

        // libmpv는 LC_NUMERIC이 "C"가 아니면 mpv_initialize()가 실패합니다.
        setlocale(LC_NUMERIC, "C")

        guard let created = lib.mpv_create() else { return nil }
        self.handle = created

        // 고화질 리얼 코덱 + Apple Silicon VideoToolbox 하드웨어 디코딩 설정
        let options: [(String, String)] = [
            ("vo", "libmpv"),
            ("hwdec", "auto-safe"),
            ("hwdec-codecs", "all"),
            ("vd-lavc-dr", "yes"),
            ("opengl-pbo", "yes"),
            ("video-timing-offset", "0"),
            ("video-sync", "audio"),
            ("scale", "bilinear"),
            ("cscale", "bilinear"),
            ("dscale", "bilinear"),
            ("dither-depth", "auto"),
            ("deinterlace", "auto"),
            ("hr-seek", "yes"),
            ("hr-seek-framedrop", "yes"),
            ("audio-pitch-correction", "yes"),
            ("audio-client-name", "VAutoLang"),
            ("keep-open", "yes"),
            ("sid", "no"),
            ("osc", "no"),
            ("osd-level", "0"),
            ("input-default-bindings", "no"),
            ("input-vo-keyboard", "no"),
            ("ytdl", "no"),
            ("terminal", "no"),
            ("msg-level", "all=error")
        ]
        for (key, value) in options {
            _ = setOption(key, value)
        }

        let initStatus = lib.mpv_initialize(created)
        guard initStatus >= 0 else {
            lib.mpv_terminate_destroy(created)
            self.handle = nil
            return nil
        }

        let opaqueSelf = Unmanaged.passUnretained(self).toOpaque()
        _ = "time-pos".withCString { lib.mpv_observe_property(created, Self.observeTimePos, $0, MPVLibrary.formatDouble) }
        _ = "duration".withCString { lib.mpv_observe_property(created, Self.observeDuration, $0, MPVLibrary.formatDouble) }
        _ = "pause".withCString { lib.mpv_observe_property(created, Self.observePause, $0, MPVLibrary.formatFlag) }
        _ = "eof-reached".withCString { lib.mpv_observe_property(created, Self.observeEOFReached, $0, MPVLibrary.formatFlag) }
        lib.mpv_set_wakeup_callback(created, mpvWakeupTrampoline, opaqueSelf)
    }

    deinit {
        shutdown()
    }

    // MARK: - 공개 재생 제어 API

    func load(url: URL, startTime: TimeInterval, autoPlay: Bool, volume: Double, speed: Double) {
        let shouldLoadImmediately: Bool = stateLock.withLock {
            guard !isShuttingDown, handle != nil else { return false }
            pendingURL = url
            pendingStartTime = max(0, startTime)
            pendingAutoPlay = autoPlay
            currentVolume = volume
            currentSpeed = speed
            lastObservedTime = max(0, startTime)
            lastObservedDuration = 0
            lastObservedPlaying = autoPlay
            lastObservedEOF = false
            // 화면이 없다고 미루면 이전 파일이 계속 돌아 컷 경계에서 재생이 멈춥니다.
            return renderContext != nil || hasDispatchedLoad
        }
        applyVolumeInternal(volume)
        applySpeedInternal(speed)
        if shouldLoadImmediately {
            dispatchLoadPendingFile()
        }
    }

    func stop() {
        stateLock.withLock {
            pendingURL = nil
            hasDispatchedLoad = false
            lastObservedPlaying = false
            lastObservedEOF = false
        }
        runCommandAsync(["stop"])
    }

    func play() {
        // 화면이 붙기 전에 누른 재생도 나중에 파일을 불러올 때 지킵니다.
        // mpv는 값이 바뀔 때만 알려 주므로, 이미 재생으로 되어 있어도 상태가 맞도록 직접 적습니다.
        let atEOF = stateLock.withLock {
            pendingAutoPlay = true
            lastObservedPlaying = true
            return lastObservedEOF
        }
        if atEOF {
            seek(to: 0, exact: true)
        }
        setFlagProperty("pause", value: false)
    }

    func pause() {
        stateLock.withLock {
            pendingAutoPlay = false
            lastObservedPlaying = false
        }
        setFlagProperty("pause", value: true)
    }

    func togglePlayback() {
        if stateLock.withLock({ lastObservedPlaying }) { pause() } else { play() }
    }

    func seek(to seconds: TimeInterval, exact: Bool) {
        let clamped = max(0, seconds)
        let version: UInt64 = stateLock.withLock {
            lastObservedTime = clamped
            pendingSeekVersion &+= 1
            return pendingSeekVersion
        }
        // 메인 스레드를 막지 않고 최신 스크럽 위치만 코얼레싱(coalesce)하여 부드럽게 탐색합니다.
        commandQueue.async { [weak self] in
            guard let self else { return }
            let latest = self.stateLock.withLock { self.pendingSeekVersion }
            if !exact && version != latest { return }
            let mode = exact ? "absolute+exact" : "absolute+keyframes"
            self.runCommandAsync(["seek", String(format: "%.3f", clamped), mode])
        }
    }

    func seek(by delta: TimeInterval, exact: Bool) {
        let current = stateLock.withLock { lastObservedTime }
        seek(to: max(0, current + delta), exact: exact)
    }

    func setVolume(_ normalizedVolume: Double) {
        let clamped = min(1.0, max(0.0, normalizedVolume))
        stateLock.withLock { currentVolume = clamped }
        applyVolumeInternal(clamped)
    }

    func setSpeed(_ speed: Double) {
        let clamped = min(3.0, max(0.1, speed))
        stateLock.withLock { currentSpeed = clamped }
        applySpeedInternal(clamped)
    }

    func setVideoAppearance(enabled: Bool, brightness: Double, contrast: Double, saturation: Double) {
        // AppModel VideoAppearance: brightness (-0.3...0.3), contrast (0.5...1.8), saturation (0...2.0)
        // mpv properties: brightness (-100...100), contrast (-100...100), saturation (-100...100)
        let b = enabled ? Int64((brightness * 100.0).rounded()) : 0
        let c = enabled ? Int64(((contrast - 1.0) * 100.0).rounded()) : 0
        let s = enabled ? Int64(((saturation - 1.0) * 100.0).rounded()) : 0
        setInt64Property("brightness", value: max(-100, min(100, b)))
        setInt64Property("contrast", value: max(-100, min(100, c)))
        setInt64Property("saturation", value: max(-100, min(100, s)))
    }

    func shutdown() {
        let (h, rc, layer): (MPVLibrary.MPVHandle?, MPVLibrary.MPVRenderContext?, MPVOpenGLLayer?) = stateLock.withLock {
            guard !isShuttingDown else { return (nil, nil, nil) }
            isShuttingDown = true
            let h = handle
            let rc = renderContext
            let l = attachedLayer
            handle = nil
            renderContext = nil
            attachedLayer = nil
            return (h, rc, l)
        }

        if let h {
            lib.mpv_set_wakeup_callback(h, nil, nil)
        }
        if let rc {
            lib.mpv_render_context_set_update_callback(rc, nil, nil)
            if let cgl = layer?.cglContextForCleanup {
                CGLLockContext(cgl)
                CGLSetCurrentContext(cgl)
                lib.mpv_render_context_free(rc)
                CGLSetCurrentContext(nil)
                CGLUnlockContext(cgl)
            } else {
                lib.mpv_render_context_free(rc)
            }
        }
        if let h {
            lib.mpv_terminate_destroy(h)
        }
    }

    // MARK: - OpenGL Render Context Lifecycle (CAOpenGLLayer 연동)

    func attachRenderContext(cglContext: CGLContextObj, layer: MPVOpenGLLayer) {
        // 화면을 바꿀 때 새 화면이 옛 화면보다 먼저 붙을 수 있습니다. mpv는 화면을 하나만 허용하므로 옛것을 먼저 뗍니다.
        let previous = stateLock.withLock { renderContext != nil && attachedLayer !== layer ? attachedLayer : nil }
        if let previous { detachRenderContext(cglContext: previous.cglContextForCleanup, layer: previous) }
        let h: MPVLibrary.MPVHandle? = stateLock.withLock {
            guard !isShuttingDown, renderContext == nil else { return nil }
            attachedLayer = layer
            return handle
        }
        guard let h else { return }

        CGLLockContext(cglContext)
        CGLSetCurrentContext(cglContext)
        defer {
            CGLSetCurrentContext(nil)
            CGLUnlockContext(cglContext)
        }

        // C ABI 정밀 레이아웃으로 mpv_opengl_init_params & mpv_render_param[3] 구성
        let initParamsBuf = UnsafeMutableRawBufferPointer.allocate(byteCount: 16, alignment: 8)
        defer { initParamsBuf.deallocate() }
        let procFn: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> UnsafeMutableRawPointer? = mpvGetOpenGLProcAddress
        initParamsBuf.storeBytes(of: procFn, toByteOffset: 0, as: (@convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> UnsafeMutableRawPointer?).self)
        initParamsBuf.storeBytes(of: lib.openGLHandle, toByteOffset: 8, as: UnsafeMutableRawPointer?.self)

        let apiType = strdup("opengl")
        defer { free(apiType) }

        // mpv_render_param 배열 (각 16바이트: Int32 type @ 0, void* data @ 8), 마지막은 INVALID(0)
        let paramsBuf = UnsafeMutableRawBufferPointer.allocate(byteCount: 16 * 3, alignment: 8)
        defer { paramsBuf.deallocate() }
        paramsBuf.initializeMemory(as: UInt8.self, repeating: 0)
        paramsBuf.storeBytes(of: MPVLibrary.renderParamAPIType, toByteOffset: 0, as: Int32.self)
        paramsBuf.storeBytes(of: UnsafeMutableRawPointer(apiType), toByteOffset: 8, as: UnsafeMutableRawPointer?.self)
        paramsBuf.storeBytes(of: MPVLibrary.renderParamOpenGLInitParams, toByteOffset: 16, as: Int32.self)
        paramsBuf.storeBytes(of: initParamsBuf.baseAddress, toByteOffset: 24, as: UnsafeMutableRawPointer?.self)
        paramsBuf.storeBytes(of: MPVLibrary.renderParamInvalid, toByteOffset: 32, as: Int32.self)

        var createdRC: MPVLibrary.MPVRenderContext?
        let status = lib.mpv_render_context_create(&createdRC, h, paramsBuf.baseAddress)
        guard status >= 0, let createdRC else { return }

        let opaqueSelf = Unmanaged.passUnretained(self).toOpaque()
        lib.mpv_render_context_set_update_callback(createdRC, mpvRenderUpdateTrampoline, opaqueSelf)

        let hasPending: Bool = stateLock.withLock {
            guard !isShuttingDown else { return false }
            renderContext = createdRC
            if hasDispatchedLoad {
                // 화면이 바뀌면 파일을 다시 엽니다. 처음 연 위치가 아니라 지금 위치와 재생 상태로 이어 갑니다.
                pendingStartTime = lastObservedTime
                pendingAutoPlay = lastObservedPlaying
            }
            return pendingURL != nil
        }

        if hasPending {
            dispatchLoadPendingFile()
        }
    }

    func detachRenderContext(cglContext: CGLContextObj?, layer: MPVOpenGLLayer) {
        let rc: MPVLibrary.MPVRenderContext? = stateLock.withLock {
            // 이미 다른 화면으로 넘어갔으면 그 화면을 떼지 않습니다(해제 중인 레이어는 약한 참조가 nil).
            guard attachedLayer == nil || attachedLayer === layer else { return nil }
            let existing = renderContext
            renderContext = nil
            attachedLayer = nil
            return existing
        }
        guard let rc else { return }
        lib.mpv_render_context_set_update_callback(rc, nil, nil)
        if let cglContext {
            CGLLockContext(cglContext)
            CGLSetCurrentContext(cglContext)
            lib.mpv_render_context_free(rc)
            CGLSetCurrentContext(nil)
            CGLUnlockContext(cglContext)
        } else {
            lib.mpv_render_context_free(rc)
        }
    }

    func renderFrame(cglContext: CGLContextObj, width: Int32, height: Int32, layer: MPVOpenGLLayer) {
        let rc: MPVLibrary.MPVRenderContext? = stateLock.withLock {
            isShuttingDown || attachedLayer !== layer ? nil : renderContext
        }
        guard let rc, width > 0, height > 0 else {
            glClearColor(0, 0, 0, 1)
            glClear(GLbitfield(GL_COLOR_BUFFER_BIT))
            return
        }

        let updated = lib.mpv_render_context_update(rc)
        #if DEBUG
        if updated & 1 != 0 { stateLock.withLock { drawnFrames += 1 } }
        #endif

        var fboID: GLint = 0
        glGetIntegerv(GLenum(GL_DRAW_FRAMEBUFFER_BINDING), &fboID)

        // mpv_opengl_fbo (16바이트: int fbo @ 0, int w @ 4, int h @ 8, int internal_format @ 12)
        let fboBuf = UnsafeMutableRawBufferPointer.allocate(byteCount: 16, alignment: 4)
        defer { fboBuf.deallocate() }
        fboBuf.storeBytes(of: Int32(fboID), toByteOffset: 0, as: Int32.self)
        fboBuf.storeBytes(of: width, toByteOffset: 4, as: Int32.self)
        fboBuf.storeBytes(of: height, toByteOffset: 8, as: Int32.self)
        fboBuf.storeBytes(of: Int32(0), toByteOffset: 12, as: Int32.self)

        var flipY: Int32 = 1
        withUnsafeMutablePointer(to: &flipY) { flipPtr in
            let paramsBuf = UnsafeMutableRawBufferPointer.allocate(byteCount: 16 * 3, alignment: 8)
            defer { paramsBuf.deallocate() }
            paramsBuf.initializeMemory(as: UInt8.self, repeating: 0)
            paramsBuf.storeBytes(of: MPVLibrary.renderParamOpenGLFBO, toByteOffset: 0, as: Int32.self)
            paramsBuf.storeBytes(of: fboBuf.baseAddress, toByteOffset: 8, as: UnsafeMutableRawPointer?.self)
            paramsBuf.storeBytes(of: MPVLibrary.renderParamFlipY, toByteOffset: 16, as: Int32.self)
            paramsBuf.storeBytes(of: UnsafeMutableRawPointer(flipPtr), toByteOffset: 24, as: UnsafeMutableRawPointer?.self)
            paramsBuf.storeBytes(of: MPVLibrary.renderParamInvalid, toByteOffset: 32, as: Int32.self)

            _ = lib.mpv_render_context_render(rc, paramsBuf.baseAddress)
        }
        lib.mpv_render_context_report_swap(rc)
    }

    func notifyFrameNeedsDisplay() {
        let layer = stateLock.withLock { isShuttingDown ? nil : attachedLayer }
        guard let layer else { return }
        layer.requestFrameDraw()
    }

    // MARK: - Event Queue Drain

    func scheduleEventDrain() {
        eventQueue.async { [weak self] in
            self?.drainEvents()
        }
    }

    private func drainEvents() {
        while true {
            let h: MPVLibrary.MPVHandle? = stateLock.withLock { isShuttingDown ? nil : handle }
            guard let h, let rawEvent = lib.mpv_wait_event(h, 0) else { return }
            let eventID = rawEvent.load(fromByteOffset: 0, as: Int32.self)
            if eventID == MPVLibrary.eventNone { return }
            if eventID == MPVLibrary.eventShutdown { return }

            let replyUserdata = rawEvent.load(fromByteOffset: 8, as: UInt64.self)
            let dataPtr = rawEvent.load(fromByteOffset: 16, as: UnsafeMutableRawPointer?.self)

            switch eventID {
            case MPVLibrary.eventFileLoaded:
                let (vol, spd) = stateLock.withLock { (currentVolume, currentSpeed) }
                applyVolumeInternal(vol)
                applySpeedInternal(spd)
                publishState(force: true)

            case MPVLibrary.eventPropertyChange:
                guard let propPtr = dataPtr else { continue }
                let format = propPtr.load(fromByteOffset: 8, as: Int32.self)
                let propData = propPtr.load(fromByteOffset: 16, as: UnsafeMutableRawPointer?.self)
                guard let propData else { continue }

                var shouldForceNotify = false
                if replyUserdata == Self.observeTimePos && format == MPVLibrary.formatDouble {
                    let t = propData.load(as: Double.self)
                    if t.isFinite && t >= 0 {
                        stateLock.withLock { lastObservedTime = t }
                    }
                } else if replyUserdata == Self.observeDuration && format == MPVLibrary.formatDouble {
                    let d = propData.load(as: Double.self)
                    if d.isFinite && d > 0 {
                        stateLock.withLock { lastObservedDuration = d }
                        shouldForceNotify = true
                    }
                } else if replyUserdata == Self.observePause && format == MPVLibrary.formatFlag {
                    let paused = propData.load(as: Int32.self) != 0
                    stateLock.withLock { lastObservedPlaying = !paused }
                    shouldForceNotify = true
                } else if replyUserdata == Self.observeEOFReached && format == MPVLibrary.formatFlag {
                    let eof = propData.load(as: Int32.self) != 0
                    stateLock.withLock {
                        lastObservedEOF = eof
                        if eof { lastObservedPlaying = false }
                    }
                    if eof {
                        shouldForceNotify = true
                    }
                }
                publishState(force: shouldForceNotify)

            default:
                break
            }
        }
    }

    private func publishState(force: Bool) {
        let now = CACurrentMediaTime()
        if displayDriven {
            let schedule = stateLock.withLock {
                guard !isShuttingDown, !stateDeliveryPending,
                      force || now - lastNotifiedTimeWall >= 0.08 else { return false }
                stateDeliveryPending = true
                lastNotifiedTimeWall = now
                return true
            }
            guard schedule else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let latest = self.stateLock.withLock {
                    self.stateDeliveryPending = false
                    return (self.lastObservedTime, self.lastObservedDuration, self.lastObservedPlaying, self.isShuttingDown)
                }
                if !latest.3 { self.onStateChange?(latest.0, latest.1, latest.2) }
            }
            return
        }
        let payload: (Double, Double, Bool, (@MainActor @Sendable (TimeInterval, TimeInterval, Bool) -> Void)?)? = stateLock.withLock {
            guard !isShuttingDown else { return nil }
            if !force && now - lastNotifiedTimeWall < 0.10 { return nil }
            lastNotifiedTimeWall = now
            return (lastObservedTime, lastObservedDuration, lastObservedPlaying, onStateChange)
        }
        guard let (t, d, p, callback) = payload, let callback else { return }
        Task { @MainActor in
            callback(t, d, p)
        }
    }

    // MARK: - Internal Helpers

    private func dispatchLoadPendingFile() {
        let snapshot: (URL, TimeInterval, Bool)? = stateLock.withLock {
            guard !isShuttingDown, let url = pendingURL else { return nil }
            hasDispatchedLoad = true
            #if DEBUG
            dispatchedLoads += 1
            #endif
            return (url, pendingStartTime, pendingAutoPlay)
        }
        guard let (url, startTime, autoPlay) = snapshot else { return }
        setStringProperty("start", value: startTime > 0.0005 ? String(format: "%.3f", startTime) : "none")
        setFlagProperty("pause", value: !autoPlay)
        runCommandAsync(["loadfile", url.path(percentEncoded: false), "replace"])
    }

    private func applyVolumeInternal(_ normalized: Double) {
        let mpvVol = max(0.0, min(100.0, normalized * 100.0))
        setDoubleProperty("volume", value: mpvVol)
    }

    private func applySpeedInternal(_ speed: Double) {
        setDoubleProperty("speed", value: max(0.1, min(3.0, speed)))
    }

    @discardableResult
    private func setOption(_ name: String, _ value: String) -> Int32 {
        guard let h = stateLock.withLock({ isShuttingDown ? nil : handle }) else { return -1 }
        return name.withCString { n in
            value.withCString { v in
                lib.mpv_set_option_string(h, n, v)
            }
        }
    }

    private func setStringProperty(_ name: String, value: String) {
        commandQueue.async { [weak self] in
            guard let self, let h = self.stateLock.withLock({ self.isShuttingDown ? nil : self.handle }) else { return }
            _ = name.withCString { n in
                value.withCString { v in
                    self.lib.mpv_set_property_string(h, n, v)
                }
            }
        }
    }

    private func setDoubleProperty(_ name: String, value: Double) {
        commandQueue.async { [weak self] in
            guard let self, let h = self.stateLock.withLock({ self.isShuttingDown ? nil : self.handle }) else { return }
            var mutable = value
            _ = name.withCString { n in
                withUnsafeMutablePointer(to: &mutable) { ptr in
                    self.lib.mpv_set_property(h, n, MPVLibrary.formatDouble, ptr)
                }
            }
        }
    }

    private func setInt64Property(_ name: String, value: Int64) {
        commandQueue.async { [weak self] in
            guard let self, let h = self.stateLock.withLock({ self.isShuttingDown ? nil : self.handle }) else { return }
            var mutable = value
            _ = name.withCString { n in
                withUnsafeMutablePointer(to: &mutable) { ptr in
                    self.lib.mpv_set_property(h, n, MPVLibrary.formatInt64, ptr)
                }
            }
        }
    }

    private func setFlagProperty(_ name: String, value: Bool) {
        commandQueue.async { [weak self] in
            guard let self, let h = self.stateLock.withLock({ self.isShuttingDown ? nil : self.handle }) else { return }
            var flag: Int32 = value ? 1 : 0
            _ = name.withCString { n in
                withUnsafeMutablePointer(to: &flag) { ptr in
                    self.lib.mpv_set_property(h, n, MPVLibrary.formatFlag, ptr)
                }
            }
        }
    }

    private func runCommandAsync(_ args: [String]) {
        guard let h = stateLock.withLock({ isShuttingDown ? nil : handle }) else { return }
        var cStrings: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
        cStrings.append(nil)
        var constPtrs: [UnsafePointer<CChar>?] = cStrings.map { $0.map { UnsafePointer($0) } }
        constPtrs.withUnsafeMutableBufferPointer { buf in
            _ = lib.mpv_command_async(h, 0, buf.baseAddress)
        }
        for ptr in cStrings {
            if let ptr { free(ptr) }
        }
    }
}

// MARK: - CAOpenGLLayer & SwiftUI Surface

private struct WeakMPVLayerBox: @unchecked Sendable {
    weak var layer: MPVOpenGLLayer?
}

final class MPVOpenGLLayer: CAOpenGLLayer, @unchecked Sendable {
    weak var engine: MPVPlayerEngine?
    private(set) var cglContextForCleanup: CGLContextObj?
    private let drawFlagLock = NSLock()
    private var drawScheduled = false
    private var displayDriven = false
    private var needsFrame = true
    private var lastSize = CGSize.zero

    func configureDisplayClock(_ enabled: Bool) {
        drawFlagLock.withLock {
            displayDriven = enabled
            needsFrame = true
        }
        isAsynchronous = enabled
    }

    override func canDraw(inCGLContext ctx: CGLContextObj, pixelFormat pf: CGLPixelFormatObj,
                          forLayerTime t: CFTimeInterval, displayTime ts: UnsafePointer<CVTimeStamp>?) -> Bool {
        let size = CGSize(width: bounds.width * contentsScale, height: bounds.height * contentsScale)
        return drawFlagLock.withLock {
            guard displayDriven else { return true }
            guard needsFrame || lastSize != size else { return false }
            lastSize = size
            needsFrame = false
            return true
        }
    }

    override init() {
        super.init()
        isAsynchronous = false
        drawsAsynchronously = true
        isOpaque = true
        backgroundColor = NSColor.black.cgColor
    }

    override init(layer: Any) {
        super.init(layer: layer)
        if let other = layer as? MPVOpenGLLayer {
            self.engine = other.engine
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func requestFrameDraw() {
        let shouldDispatch: Bool = drawFlagLock.withLock {
            // Core Animation polls canDraw on its display clock. No main-thread hop per frame.
            if displayDriven { needsFrame = true; return false }
            if drawScheduled { return false }
            drawScheduled = true
            return true
        }
        guard shouldDispatch else { return }
        let box = WeakMPVLayerBox(layer: self)
        DispatchQueue.main.async {
            guard let layer = box.layer else { return }
            layer.drawFlagLock.withLock { layer.drawScheduled = false }
            layer.setNeedsDisplay()
        }
    }

    override func copyCGLPixelFormat(forDisplayMask mask: UInt32) -> CGLPixelFormatObj {
        let attrs: [CGLPixelFormatAttribute] = [
            kCGLPFAOpenGLProfile, CGLPixelFormatAttribute(kCGLOGLPVersion_3_2_Core.rawValue),
            kCGLPFAAccelerated,
            kCGLPFADoubleBuffer,
            kCGLPFASupportsAutomaticGraphicsSwitching,
            kCGLPFAColorSize, CGLPixelFormatAttribute(24),
            kCGLPFAAlphaSize, CGLPixelFormatAttribute(8),
            CGLPixelFormatAttribute(0)
        ]
        var pixelFormat: CGLPixelFormatObj?
        var numScreens: GLint = 0
        CGLChoosePixelFormat(attrs, &pixelFormat, &numScreens)
        if let pixelFormat { return pixelFormat }
        return super.copyCGLPixelFormat(forDisplayMask: mask)
    }

    override func copyCGLContext(forPixelFormat pf: CGLPixelFormatObj) -> CGLContextObj {
        let ctx = super.copyCGLContext(forPixelFormat: pf)
        cglContextForCleanup = ctx
        // swapInterval = 0: CoreAnimation이 디스플레이 VSync에 맞춰 합성하므로
        // CGLFlushDrawable이 메인/CA 스레드를 블로킹하지 않아 편집 타임라인 UI와 동시에 60fps로 부드럽게 동작합니다.
        var swapInterval: GLint = 0
        CGLSetParameter(ctx, kCGLCPSwapInterval, &swapInterval)
        engine?.attachRenderContext(cglContext: ctx, layer: self)
        return ctx
    }

    override func releaseCGLContext(_ ctx: CGLContextObj) {
        engine?.detachRenderContext(cglContext: ctx, layer: self)
        if cglContextForCleanup == ctx {
            cglContextForCleanup = nil
        }
        super.releaseCGLContext(ctx)
    }

    override func draw(
        inCGLContext ctx: CGLContextObj,
        pixelFormat pf: CGLPixelFormatObj,
        forLayerTime t: CFTimeInterval,
        displayTime ts: UnsafePointer<CVTimeStamp>?
    ) {
        CGLLockContext(ctx)
        CGLSetCurrentContext(ctx)
        let pixelWidth = Int32(max(1, (bounds.width * contentsScale).rounded()))
        let pixelHeight = Int32(max(1, (bounds.height * contentsScale).rounded()))
        engine?.renderFrame(cglContext: ctx, width: pixelWidth, height: pixelHeight, layer: self)
        super.draw(inCGLContext: ctx, pixelFormat: pf, forLayerTime: t, displayTime: ts)
        CGLUnlockContext(ctx)
    }
}

final class MPVVideoHostView: NSView {
    let glLayer = MPVOpenGLLayer()

    init(engine: MPVPlayerEngine) {
        super.init(frame: .zero)
        glLayer.engine = engine
        glLayer.configureDisplayClock(engine.displayDriven)
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func makeBackingLayer() -> CALayer {
        glLayer
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let scale = window?.backingScaleFactor, scale > 0 {
            glLayer.contentsScale = scale
        }
        glLayer.setNeedsDisplay()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if let scale = window?.backingScaleFactor, scale > 0 {
            glLayer.contentsScale = scale
        }
        glLayer.setNeedsDisplay()
    }

    override func setFrameSize(_ newSize: NSSize) {
        guard frame.size != newSize else { return }
        super.setFrameSize(newSize)
        glLayer.setNeedsDisplay()
    }
}

/// SwiftUI에서 `MPVPlayerEngine`을 표시하는 네이티브 OpenGL/VideoToolbox 비디오 표면입니다.
struct MPVPlayerSurface: NSViewRepresentable {
    let engine: MPVPlayerEngine

    func makeNSView(context: Context) -> MPVVideoHostView {
        MPVVideoHostView(engine: engine)
    }

    func updateNSView(_ view: MPVVideoHostView, context: Context) {
        if view.glLayer.engine !== engine {
            let oldEngine = view.glLayer.engine
            let existingCtx = view.glLayer.cglContextForCleanup
            oldEngine?.detachRenderContext(cglContext: existingCtx, layer: view.glLayer)
            view.glLayer.engine = engine
            view.glLayer.configureDisplayClock(engine.displayDriven)
            if let existingCtx {
                engine.attachRenderContext(cglContext: existingCtx, layer: view.glLayer)
            }
            view.glLayer.setNeedsDisplay()
        }
    }
}
