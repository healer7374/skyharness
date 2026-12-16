import Foundation

public enum AppLanguage: String, Codable, Sendable, CaseIterable {
    case system
    case zhHans = "zh-Hans"
    case en

    /// Resolves `.system` against the user's preferred OS languages.
    public func resolved(preferredLanguages: [String] = Locale.preferredLanguages) -> ResolvedLanguage {
        switch self {
        case .zhHans:
            return .zhHans
        case .en:
            return .en
        case .system:
            if let first = preferredLanguages.first?.lowercased(), first.hasPrefix("zh") {
                return .zhHans
            }
            return .en
        }
    }
}

public enum ResolvedLanguage: String, Codable, Sendable, CaseIterable {
    case zhHans = "zh-Hans"
    case en
}

public enum VoiceLanguagePreference: String, Codable, Sendable, CaseIterable {
    /// Speak in the same language as the active UI language.
    case followUI
    /// Automatically match whichever language the user speaks.
    case autoDetect
    /// Always speak in Simplified Chinese.
    case zhHans = "zh-Hans"
    /// Always speak in English.
    case en
}

/// Centralized, type-safe localization catalog enabling instant zero-restart hot-switching
/// across SwiftPM macOS targets without relying on bundle-restarted `.lproj` loading.
public enum L10n {
    public static func text(_ key: Key, language: ResolvedLanguage) -> String {
        switch language {
        case .zhHans:
            return zhHansTable[key] ?? enTable[key] ?? key.rawValue
        case .en:
            return enTable[key] ?? key.rawValue
        }
    }

    public static func languageInstruction(
        uiLanguage: ResolvedLanguage,
        voicePreference: VoiceLanguagePreference
    ) -> String {
        let labelNote = uiLanguage == .zhHans
            ? "For all on-screen visual annotation labels (highlight_region / draw_arrow), write concise Simplified Chinese labels."
            : "For all on-screen visual annotation labels (highlight_region / draw_arrow), write concise English labels."

        let speechNote: String
        switch voicePreference {
        case .followUI:
            speechNote = uiLanguage == .zhHans
                ? "Speak naturally and concisely in Simplified Chinese by default unless the user explicitly asks for another language."
                : "Speak naturally and concisely in English by default unless the user explicitly asks for another language."
        case .autoDetect:
            speechNote = "Automatically reply in whichever spoken language the user uses in each turn."
        case .zhHans:
            speechNote = "Always reply in natural, concise Simplified Chinese."
        case .en:
            speechNote = "Always reply in natural, concise English."
        }
        return "\(speechNote) \(labelNote)"
    }

    public enum Key: String, Sendable {
        // Window & Tabs
        case windowTitle
        case tabLiveControl
        case tabModelsKeys
        case tabTraceInspector

        // Language names
        case langSystem
        case langZhHans
        case langEn
        case voiceLangFollowUI
        case voiceLangAutoDetect
        case voiceLangZhHans
        case voiceLangEn

        // Header & Modes
        case appTitleMac
        case hotkeyHintMac
        case modeGuide
        case modeAct
        case modeActDry
        case triggerToggle
        case triggerPTT
        case dryRun
        case startLive
        case stopLive
        case showHUD
        case hideHUD
        case showHideHUD

        // Menu Bar
        case menuStartLive
        case menuStopLive
        case menuSwitchToAct
        case menuSwitchToGuide
        case menuTestOverlay
        case menuTestCapture
        case menuTestAX
        case menuEmergencyStop
        case menuQuit

        // HUD States & Controls
        case hudReady
        case hudConnecting
        case hudListening
        case hudListeningPTT
        case hudSpeakingPTT
        case hudIdle
        case hudInterrupted
        case hudStoppedPrefix
        case hudPausedTakeover
        case hudClearLocksReady
        case hudConfirmButton
        case hudCancelButton
        case hudConfirmPrefix
        case hudTooltipToggleLive
        case hudTooltipEmergencyStop

        // Permissions
        case sectionPermissions
        case permScreenRecording
        case permAccessibility
        case permMicrophone
        case permGranted
        case permRequest
        case permRefresh

        // Worker Section
        case sectionWorkerPrefix
        case workerGoalPlaceholder
        case workerDispatch
        case workerCancel

        // Diagnostics Section
        case sectionDiagnostics
        case diagOverlay
        case diagCapture
        case diagAX
        case diagHighRisk
        case diagClearStopLock
        case diagLastCapture
        case diagLastAX
        case diagTraceDir
        case diagNotCaptured
        case diagNotInspected
        case diagOverlayLabel
        case diagArrowLabel

        // Logs
        case sectionEventLog

        // Models & Settings Tab
        case sectionLanguage
        case labelInterfaceLanguage
        case labelVoiceLanguage
        case sectionFastPath
        case labelLiveProvider
        case labelLiveModel
        case labelDoubaoAppID
        case labelDoubaoSpeaker
        case labelCustomBaseURL
        case sectionPresets
        case presetDoubaoFull
        case presetGeminiFull
        case presetHybrid
        case sectionSlowPath
        case labelWorkerProvider
        case labelWorkerModelID
        case labelWorkerBaseURL
        case sectionAPIKeys
        case keyConfiguredPlaceholder
        case keyPastePlaceholder
        case keySave
        case keyGeminiLabel
        case keyDoubaoArkLabel
        case keyDoubaoSpeechLabel
        case keyAnthropicLabel
        case keyOpenAILabel
        case sectionAdaptive
        case labelFrameDiffThreshold
        case labelStaticHeartbeat
        case buttonResetSettings

        // Trace Inspector Tab
        case traceRecordedSessions
        case traceRefresh
        case traceEventsSuffix
        case traceTimelineTitle
        case traceSnapshotPreview

        // Aurora UI New Keys
        case phaseStandby
        case phaseListening
        case phaseThinking
        case phaseExecuting
        case navCommand
        case navSettings
        case navTraces
        case timelineHeader
        case timelineClear
        case timelineEmptyTitle
        case timelineEmptySubtitle
        case quickActionsTitle
        case permissionsBannerTitle
        case permissionsBannerFix
        case errorBannerDismiss
        case confirmBannerTitle
        case hudStopAction
        case kbdToggleLabel
        case kbdPTTLabel
        case kbdStopLabel
    }

    private static let enTable: [Key: String] = [
        .windowTitle: "SkyHarness Control Center",
        .tabLiveControl: "Live & Control",
        .tabModelsKeys: "Models & Keys",
        .tabTraceInspector: "Trace Inspector",

        .langSystem: "System",
        .langZhHans: "简体中文",
        .langEn: "English",
        .voiceLangFollowUI: "Follow UI Language",
        .voiceLangAutoDetect: "Auto-Match User Speech",
        .voiceLangZhHans: "Always Simplified Chinese",
        .voiceLangEn: "Always English",

        .appTitleMac: "SkyHarness macOS",
        .hotkeyHintMac: "⌃Space: Toggle Live • Right Option: Push-to-Talk • Double Esc: Emergency Stop",
        .modeGuide: "Guide",
        .modeAct: "Act",
        .modeActDry: "Act (Dry)",
        .triggerToggle: "Toggle",
        .triggerPTT: "PTT",
        .dryRun: "Dry-Run",
        .startLive: "Start Live",
        .stopLive: "Stop Live",
        .showHUD: "Show Floating HUD",
        .hideHUD: "Hide Floating HUD",
        .showHideHUD: "Show/Hide HUD",

        .menuStartLive: "Start Live Session (⌃Space)",
        .menuStopLive: "Stop Live Session (⌃Space)",
        .menuSwitchToAct: "Switch Mode (Guide → Act)",
        .menuSwitchToGuide: "Switch Mode (Act → Guide)",
        .menuTestOverlay: "Test Overlay Highlight",
        .menuTestCapture: "Test Screen Capture",
        .menuTestAX: "Test AX Tree Inspect",
        .menuEmergencyStop: "Emergency Stop (Double Esc)",
        .menuQuit: "Quit SkyHarness",

        .hudReady: "Ready — press ⌃Space to start",
        .hudConnecting: "Connecting to Gemini Live...",
        .hudListening: "Listening — speak anytime (barge-in enabled)",
        .hudListeningPTT: "Connected — Hold Right Option to speak",
        .hudSpeakingPTT: "Speaking (Push-to-Talk)...",
        .hudIdle: "Idle",
        .hudInterrupted: "Interrupted — listening...",
        .hudStoppedPrefix: "STOPPED",
        .hudPausedTakeover: "Paused — human moved mouse",
        .hudClearLocksReady: "Ready — safety locks cleared",
        .hudConfirmButton: "Confirm",
        .hudCancelButton: "Cancel",
        .hudConfirmPrefix: "Confirm",
        .hudTooltipToggleLive: "Toggle Live Session",
        .hudTooltipEmergencyStop: "Emergency Stop (Double Esc)",

        .sectionPermissions: "macOS TCC Permissions",
        .permScreenRecording: "Screen Recording (ScreenCaptureKit)",
        .permAccessibility: "Accessibility (AXUIElement & CGEvent)",
        .permMicrophone: "Microphone (AVAudioEngine Hardware AEC)",
        .permGranted: "Granted",
        .permRequest: "Request",
        .permRefresh: "Refresh Permissions",

        .sectionWorkerPrefix: "Slow Path Async Worker",
        .workerGoalPlaceholder: "Describe a multi-step desktop goal to test the async Worker...",
        .workerDispatch: "Dispatch Task",
        .workerCancel: "Cancel Worker",

        .sectionDiagnostics: "Native Capabilities Self-Test",
        .diagOverlay: "1. Overlay Highlight",
        .diagCapture: "2. Privacy Screen Capture",
        .diagAX: "3. Inspect AX Tree",
        .diagHighRisk: "4. High-Risk Confirmation",
        .diagClearStopLock: "Clear Stop Lock",
        .diagLastCapture: "Last Capture",
        .diagLastAX: "Last AX Tree",
        .diagTraceDir: "Trace Dir",
        .diagNotCaptured: "Not captured yet",
        .diagNotInspected: "Not inspected yet",
        .diagOverlayLabel: "SkyHarness Click-Through Highlight",
        .diagArrowLabel: "Guide Pointer",

        .sectionEventLog: "Runtime Event Log",

        .sectionLanguage: "Language & Voice",
        .labelInterfaceLanguage: "Interface Language",
        .labelVoiceLanguage: "AI Speech Language",
        .sectionPresets: "Quick Provider Presets",
        .presetDoubaoFull: "Doubao Full Stack (CN Direct)",
        .presetGeminiFull: "Gemini Full Stack (Fast)",
        .presetHybrid: "Gemini Live + Doubao Worker",
        .sectionFastPath: "Fast Path — Realtime Voice",
        .labelLiveProvider: "Voice Provider",
        .labelLiveModel: "Live Model",
        .labelDoubaoAppID: "Volcengine Speech App ID",
        .labelDoubaoSpeaker: "Doubao Voice Speaker",
        .labelCustomBaseURL: "Custom Base URL (optional)",
        .sectionSlowPath: "Slow Path — Pluggable Background Worker",
        .labelWorkerProvider: "Worker Provider",
        .labelWorkerModelID: "Worker Model ID",
        .labelWorkerBaseURL: "Custom Base URL (Volcengine Ark / OpenRouter / Ollama)",
        .sectionAPIKeys: "API Keys (macOS Keychain — Env vars override)",
        .keyConfiguredPlaceholder: "Configured (Keychain or Env)",
        .keyPastePlaceholder: "Paste key / token...",
        .keySave: "Save",
        .keyGeminiLabel: "Gemini (GEMINI_API_KEY)",
        .keyDoubaoArkLabel: "Doubao Ark Vision (ARK_API_KEY)",
        .keyDoubaoSpeechLabel: "Doubao Speech Token (VOLC_SPEECH_ACCESS_KEY)",
        .keyAnthropicLabel: "Anthropic (ANTHROPIC_API_KEY)",
        .keyOpenAILabel: "OpenAI-Compat (OPENAI_API_KEY)",
        .sectionAdaptive: "Adaptive Streaming & Persistence",
        .labelFrameDiffThreshold: "Frame Diff Threshold (MAD)",
        .labelStaticHeartbeat: "Static Idle Heartbeat",
        .buttonResetSettings: "Reset All Settings to Defaults",

        .traceRecordedSessions: "Recorded Sessions",
        .traceRefresh: "Refresh",
        .traceEventsSuffix: "events",
        .traceTimelineTitle: "Event Timeline",
        .traceSnapshotPreview: "Snapshot Preview",

        .phaseStandby: "Standby",
        .phaseListening: "Listening",
        .phaseThinking: "Thinking",
        .phaseExecuting: "Executing",
        .navCommand: "Command",
        .navSettings: "Settings",
        .navTraces: "Traces",
        .timelineHeader: "Live Intent & Execution Timeline",
        .timelineClear: "Clear",
        .timelineEmptyTitle: "Ready for voice or command",
        .timelineEmptySubtitle: "Press ⌃Space to speak naturally, or try a quick self-test below to preview Aurora overlay annotations.",
        .quickActionsTitle: "Quick Self-Test",
        .permissionsBannerTitle: "macOS permissions required for full screen & input control",
        .permissionsBannerFix: "Details",
        .errorBannerDismiss: "Dismiss",
        .confirmBannerTitle: "High-Risk Action Confirmation",
        .hudStopAction: "Stop",
        .kbdToggleLabel: "Live",
        .kbdPTTLabel: "PTT",
        .kbdStopLabel: "Stop",
    ]

    private static let zhHansTable: [Key: String] = [
        .windowTitle: "SkyHarness 控制中心",
        .tabLiveControl: "实时控屏与自检",
        .tabModelsKeys: "模型与设置",
        .tabTraceInspector: "轨迹回看",

        .langSystem: "跟随系统",
        .langZhHans: "简体中文",
        .langEn: "English",
        .voiceLangFollowUI: "跟随界面语言",
        .voiceLangAutoDetect: "自动跟随说话语种",
        .voiceLangZhHans: "强制简体中文",
        .voiceLangEn: "强制英文",

        .appTitleMac: "SkyHarness macOS",
        .hotkeyHintMac: "⌃Space 开关语音会话 • 右 Option 按住说话 • 双击 Esc 急停",
        .modeGuide: "引导模式",
        .modeAct: "执行模式",
        .modeActDry: "执行(预演)",
        .triggerToggle: "持续对话",
        .triggerPTT: "按住说话",
        .dryRun: "预演模式",
        .startLive: "开始语音",
        .stopLive: "结束语音",
        .showHUD: "显示悬浮胶囊",
        .hideHUD: "隐藏悬浮胶囊",
        .showHideHUD: "显示/隐藏悬浮胶囊",

        .menuStartLive: "开始实时语音 (⌃Space)",
        .menuStopLive: "结束实时语音 (⌃Space)",
        .menuSwitchToAct: "切换模式（引导 → 执行）",
        .menuSwitchToGuide: "切换模式（执行 → 引导）",
        .menuTestOverlay: "测试透明画布高亮",
        .menuTestCapture: "测试隐私过滤截屏",
        .menuTestAX: "测试前台 AX 控件树",
        .menuEmergencyStop: "紧急停止（双击 Esc）",
        .menuQuit: "退出 SkyHarness",

        .hudReady: "就绪 — 按 ⌃Space 开启语音",
        .hudConnecting: "正在连接实时语音...",
        .hudListening: "聆听中 — 随时开口即可打断",
        .hudListeningPTT: "已连接 — 按住右 Option 键说话",
        .hudSpeakingPTT: "正在说话（按住说话模式）...",
        .hudIdle: "空闲",
        .hudInterrupted: "已打断 — 继续聆听中...",
        .hudStoppedPrefix: "已急停",
        .hudPausedTakeover: "已暂停 — 检测到你移动了鼠标",
        .hudClearLocksReady: "已就绪 — 安全锁已解除",
        .hudConfirmButton: "确认执行",
        .hudCancelButton: "取消",
        .hudConfirmPrefix: "请确认",
        .hudTooltipToggleLive: "开关实时语音会话",
        .hudTooltipEmergencyStop: "紧急停止（双击 Esc）",

        .sectionPermissions: "macOS 系统权限",
        .permScreenRecording: "屏幕录制（ScreenCaptureKit 采屏）",
        .permAccessibility: "辅助功能（AX 控件树与键鼠控制）",
        .permMicrophone: "麦克风（硬件回声消除实时语音）",
        .permGranted: "已授权",
        .permRequest: "请求权限",
        .permRefresh: "刷新权限状态",

        .sectionWorkerPrefix: "后台异步任务 Worker",
        .workerGoalPlaceholder: "输入一个多步桌面目标，测试后台异步 Worker 自动执行...",
        .workerDispatch: "派发任务",
        .workerCancel: "取消任务",

        .sectionDiagnostics: "原生能力快速自检",
        .diagOverlay: "1. 画布高亮测试",
        .diagCapture: "2. 隐私截屏测试",
        .diagAX: "3. AX 控件树抓取",
        .diagHighRisk: "4. 高危确认门演示",
        .diagClearStopLock: "解除急停锁定",
        .diagLastCapture: "最近截屏",
        .diagLastAX: "最近控件树",
        .diagTraceDir: "Trace 目录",
        .diagNotCaptured: "尚未截屏",
        .diagNotInspected: "尚未抓取",
        .diagOverlayLabel: "SkyHarness 点击穿透高亮框",
        .diagArrowLabel: "视觉指引箭头",

        .sectionEventLog: "运行事件日志",

        .sectionLanguage: "语言与语音偏好",
        .labelInterfaceLanguage: "界面语言",
        .labelVoiceLanguage: "AI 语音回复语言",
        .sectionPresets: "一键模型预设（快速切换国内直连 / 海外链路）",
        .presetDoubaoFull: "豆包全链路（国内直连）",
        .presetGeminiFull: "Gemini 全链路（快速版）",
        .presetHybrid: "Gemini 语音 + 豆包视觉",
        .sectionFastPath: "前台快速通道（实时语音流）",
        .labelLiveProvider: "实时语音提供商",
        .labelLiveModel: "实时语音模型",
        .labelDoubaoAppID: "火山语音 App ID",
        .labelDoubaoSpeaker: "豆包发音人 (Speaker)",
        .labelCustomBaseURL: "自定义 Base URL（可选）",
        .sectionSlowPath: "后台多步执行（可插拔视觉 Worker）",
        .labelWorkerProvider: "后台模型提供商",
        .labelWorkerModelID: "后台模型 ID / 接入点",
        .labelWorkerBaseURL: "自定义 Base URL（火山方舟 / OpenRouter / Ollama）",
        .sectionAPIKeys: "API 密钥（存 macOS 钥匙串，环境变量优先）",
        .keyConfiguredPlaceholder: "已配置（钥匙串或环境变量）",
        .keyPastePlaceholder: "粘贴 API Key / Token...",
        .keySave: "保存",
        .keyGeminiLabel: "Gemini (GEMINI_API_KEY)",
        .keyDoubaoArkLabel: "豆包视觉 · 火山方舟 (ARK_API_KEY)",
        .keyDoubaoSpeechLabel: "豆包实时语音 Token (VOLC_SPEECH_ACCESS_KEY)",
        .keyAnthropicLabel: "Anthropic (ANTHROPIC_API_KEY)",
        .keyOpenAILabel: "OpenAI 兼容 (OPENAI_API_KEY)",
        .sectionAdaptive: "自适应省流与配置持久化",
        .labelFrameDiffThreshold: "帧差分阈值 (MAD)",
        .labelStaticHeartbeat: "静止画面补帧间隔",
        .buttonResetSettings: "恢复全部默认设置",

        .traceRecordedSessions: "已录制会话",
        .traceRefresh: "刷新",
        .traceEventsSuffix: "条事件",
        .traceTimelineTitle: "事件时间线",
        .traceSnapshotPreview: "快照预览",

        .phaseStandby: "待命",
        .phaseListening: "聆听中",
        .phaseThinking: "思考中",
        .phaseExecuting: "执行中",
        .navCommand: "指挥台",
        .navSettings: "模型与设置",
        .navTraces: "轨迹回看",
        .timelineHeader: "实时意图与执行时间轴",
        .timelineClear: "清空",
        .timelineEmptyTitle: "随时待命，等你开口或下达指令",
        .timelineEmptySubtitle: "按下 ⌃Space 开启实时语音同屏，或在下方输入多步指令、一键体验极光屏幕标注。",
        .quickActionsTitle: "快速自检",
        .permissionsBannerTitle: "尚有 macOS 系统权限未授权，将影响录屏或控屏",
        .permissionsBannerFix: "展开授权",
        .errorBannerDismiss: "忽略",
        .confirmBannerTitle: "高危操作安全确认",
        .hudStopAction: "停止",
        .kbdToggleLabel: "语音",
        .kbdPTTLabel: "按住说",
        .kbdStopLabel: "急停",
    ]
}
