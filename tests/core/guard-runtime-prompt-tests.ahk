#Requires AutoHotkey v2.0 64-bit
#Warn All, StdOut

; 首次恢复是否询问取决于小助手启动时的目标运行基线，条目开关只决定
; 后续是否参与询问；旧的停止次数设置仅保留配置兼容。

try {
    RunGuardRuntimePromptTests()
    try FileAppend("GUARD_RUNTIME_PROMPT|PASS`n", "*")
    ExitApp(0)
} catch as testError {
    guardRuntimePromptFailureText := testError.File " (" testError.Line "): "
        . testError.Message "`n" testError.Stack "`n"
    try FileAppend(guardRuntimePromptFailureText, "**")
    catch {
        ; 直接双击运行时没有标准错误句柄，仍要把原始失败原因展示出来。
        try MsgBox(guardRuntimePromptFailureText, A_ScriptName, "Iconx")
    }
    ExitApp(1)
}

#Include ..\..\进程守护小助手.ahk

AssertGuardRuntimePrompt(condition, message) {
    if !condition
        throw Error(message)
}

SnapshotResumeTestLog(*) {
}

SnapshotResumeTestNormalize(path) {
    return path
}

class FailingSnapshotResumeSupervisor extends TargetSupervisor {
    ScheduleRestart(*) {
        throw Error("模拟单个目标恢复调度异常")
    }

    ScheduleVerification(*) {
        throw Error("模拟单个目标复核调度异常")
    }
}

class BatchManualStopTestProbe {
    Observe(*) {
        return ProcessObservation.Running(12345, "BATCH-TEST-ID")
    }
}

class BatchManualStopTestSpecs {
    Get(*) {
        return {Probe: {Kind: TargetProbeKind.ProcessName,
            TargetPath: "batch-test"}}
    }
}

class PromptImageTargetSpecsProvider {
    __New(probe) {
        this.Specs := {Probe: probe}
    }

    Get(*) {
        return this.Specs
    }
}

class UpgradePromptTestInspector {
    __New(livePid := 0, imagePath := "", identity := "",
        processName := "", elevation := 1) {
        this.LivePid := livePid
        this.ImagePath := imagePath
        this.Identity := identity
        this.ProcessName := processName
        this.Elevation := elevation
    }

    CaptureNativeSnapshot() {
        captured := DllCall("kernel32\GetTickCount64", "UInt64")
        processes := this.LivePid ? [{
            pid: this.LivePid,
            name: this.ProcessName,
            observedTicks: captured
        }] : []
        return {Ready: true, CapturedAtTicks: captured, Processes: processes}
    }

    GetImagePath(pid) {
        return pid == this.LivePid ? this.ImagePath : ""
    }

    GetCreationIdentity(pid) {
        return pid == this.LivePid ? this.Identity : ""
    }

    GetElevationState(pid) {
        return pid == this.LivePid ? this.Elevation : -1
    }
}

class UpgradePromptTestSnapshots {
    __New(index) {
        this.Index := index
        this.FreshRequests := 0
    }

    GetIndex(*) {
        return this.Index
    }

    Pump(*) {
        return 0
    }

    RequestFresh(*) {
        this.FreshRequests++
        return DllCall("kernel32\GetTickCount64", "UInt64")
    }

    HasFreshSnapshot(*) {
        return false
    }
}

class BatchManualStopTestStopper {
    static Active := 0
    static MaximumActive := 0
    static Started := 0

    static Reset() {
        this.Active := 0
        this.MaximumActive := 0
        this.Started := 0
    }

    Stop(*) {
        BatchManualStopTestStopper.Active++
        BatchManualStopTestStopper.Started++
        BatchManualStopTestStopper.MaximumActive := Max(
            BatchManualStopTestStopper.MaximumActive,
            BatchManualStopTestStopper.Active)
        try {
            ; 真实停止会等待窗口关闭、Ctrl+C 或强制终止。保持多个定时器
            ; 同时挂起，才能覆盖 AutoHotkey 的线程总数上限。
            Sleep(250)
            return TargetStopResult(true, TargetStopStage.AlreadyStopped)
        } finally BatchManualStopTestStopper.Active--
    }
}

RunGuardRuntimePromptTests() {
    runtime := {askBeforeRestartFromStopCount: 2}
    runtimeController := GuardRuntime(runtime, {})
    ; 启动时未运行：首次确认停止允许直接恢复；后续确认停止始终询问，
    ; 与旧的 AskBeforeRestartFromStopCount 数值无关。
    stoppedAtStartup := TargetSupervisor({AskBeforeRestart: true})
    stoppedAtStartup.CaptureStartupObservation(false)
    AssertGuardRuntimePrompt(!runtimeController.ShouldPromptAfterConfirmedStop(
        stoppedAtStartup) && stoppedAtStartup.StopCountSinceGuardReset == 1,
        "启动时未运行的目标首次确认停止错误显示了恢复选择")
    AssertGuardRuntimePrompt(runtimeController.ShouldPromptAfterConfirmedStop(
        stoppedAtStartup) && stoppedAtStartup.StopCountSinceGuardReset == 2,
        "启动时未运行的目标后续确认停止没有显示恢复选择")
    stoppedAtStartup.ResetGuardAttemptState()
    AssertGuardRuntimePrompt(runtimeController.ShouldPromptAfterConfirmedStop(
        stoppedAtStartup),
        "重置本轮守护状态后错误地再次跳过恢复询问")

    ; 启动时已运行：首次确认停止立即询问。
    runningAtStartup := TargetSupervisor({AskBeforeRestart: true})
    runningAtStartup.CaptureStartupObservation(true)
    AssertGuardRuntimePrompt(runtimeController.ShouldPromptAfterConfirmedStop(
        runningAtStartup) && runningAtStartup.StopCountSinceGuardReset == 1,
        "启动时运行中的目标首次确认停止没有显示恢复选择")

    noPromptSupervisor := TargetSupervisor({AskBeforeRestart: false})
    noPromptSupervisor.CaptureStartupObservation(true)
    AssertGuardRuntimePrompt(!runtimeController.ShouldPromptAfterConfirmedStop(
        noPromptSupervisor), "未开启询问恢复的条目仍显示了恢复选择")

    ; 迟到的停止回调不能清理已经进入下一代的手动结束事务。
    manualStopSupervisor := TargetSupervisor()
    manualStopSupervisor.ManualStopRequested := true
    manualStopSupervisor.ManualStopGeneration :=
        manualStopSupervisor.Generation
    AssertGuardRuntimePrompt(!ClearManualStopRequest(manualStopSupervisor,
        manualStopSupervisor.Generation + 1)
        && manualStopSupervisor.ManualStopRequested,
        "旧代际停止回调错误清理了当前手动结束请求")
    AssertGuardRuntimePrompt(ClearManualStopRequest(manualStopSupervisor,
        manualStopSupervisor.Generation)
        && !manualStopSupervisor.ManualStopRequested
        && manualStopSupervisor.ManualStopGeneration == 0,
        "当前代际停止回调没有正确清理手动结束请求")

    ; 询问窗口必须可以被后台运行状态轮询取消；取消后迟到的默认选择
    ; 不能再把已经运行中的目标暂停，且窗口关闭回调只执行一次。
    promptSupervisor := TargetSupervisor({Enabled: 1,
        StopPromptPending: true,
        StopPromptGeneration: 1,
        Pending: true})
    promptCloseCalls := 0
    promptToken := {Cancelled: false, CancelValue: "external-running",
        Close: (*) => promptCloseCalls++}
    promptSupervisor.StopPromptCancellation := promptToken
    AssertGuardRuntimePrompt(promptSupervisor.CancelStopPrompt(
        "external-running")
        && promptToken.Cancelled
        && promptToken.CancelValue == "external-running"
        && promptCloseCalls == 1
        && !promptSupervisor.StopPromptPending
        && !promptSupervisor.Pending
        && promptSupervisor.StopPromptCancellation == "",
        "后台运行状态没有完整取消恢复询问窗口")
    AssertGuardRuntimePrompt(!promptSupervisor.CancelStopPrompt(
        "external-running") && promptCloseCalls == 1,
        "恢复询问窗口取消不是幂等的")
    ordinaryTaskSupervisor := TargetSupervisor({Pending: true,
        TargetStartTicks: 5000})
    AssertGuardRuntimePrompt(!ordinaryTaskSupervisor.CancelStopPrompt()
        && ordinaryTaskSupervisor.Pending
        && ordinaryTaskSupervisor.TargetStartTicks == 5000,
        "没有恢复询问时取消动作错误清除了普通重启任务")

    ; 等待询问时 Pending 不能阻断后台轮询；检测到目标已自行恢复后，
    ; 运行态回调必须被调用，从而触发询问窗口的自动关闭。
    promptPollCounters := {Observed: 0, RunningUpdates: 0,
        IdentityChecks: 0, SubjectChecks: 0, Errors: 0,
        LastError: ""}
    promptPollRuntime := {appStates: Map(), appOrder: ["prompt-target"],
        guardWorkGate: GuardWorkGate(),
        scheduler: WatchdogScheduler("", false),
        processSnapshots: {Pump: (*) => 0}}
    promptPollRuntime.appStates.CaseSense := "Off"
    promptPollState := TargetSupervisor({Enabled: 1, Pending: true,
        StopPromptPending: true, StopPromptGeneration: 1})
    promptPollRuntime.appStates["prompt-target"] := promptPollState
    promptPollController := GuardRuntime(promptPollRuntime, {
        StateProcessIdentityIsValid: (*) =>
            (promptPollCounters.IdentityChecks++, false),
        TargetSubjectExists: (*) =>
            (promptPollCounters.SubjectChecks++, true),
        ObserveTarget: (*) => (promptPollCounters.Observed++,
            ProcessObservation.Running(24680, "PROMPT-TEST-ID")),
        SetProcessIdentity: (*) => 0,
        UpdateRunningState: (path, stateObj, generation) =>
            (promptPollCounters.RunningUpdates++, stateObj.Pending := false),
        Log: (message) => (promptPollCounters.Errors++,
            promptPollCounters.LastError := message),
        LogSlow: (*) => 0,
        NormalizeTargetPath: (path) => path,
        Now: (*) => 1000
    })
    promptPollController.MonitorTick()
    AssertGuardRuntimePrompt(promptPollCounters.Observed == 1
        && promptPollCounters.RunningUpdates == 1
        && promptPollState.StartupObservationCaptured
        && promptPollState.StartupObservedRunning,
        "等待恢复询问时后台没有继续轮询运行状态（探测："
            promptPollCounters.Observed "，运行更新："
            promptPollCounters.RunningUpdates "，启用："
            promptPollState.Enabled "，待处理：" promptPollState.Pending
            "，询问：" promptPollState.StopPromptPending "，错误："
            promptPollCounters.LastError "，身份："
            promptPollCounters.IdentityChecks "，主体："
            promptPollCounters.SubjectChecks "）")

    ; 验证真实的运行态适配入口也会执行同一取消动作，而不是只依赖
    ; MonitorTick 测试替身恰好清除 Pending。
    runningAdapterState := TargetSupervisor({Enabled: 1,
        StopPromptPending: true, StopPromptGeneration: 1, Pending: true})
    adapterCloseCalls := 0
    runningAdapterToken := {Cancelled: false,
        Close: (*) => adapterCloseCalls++}
    runningAdapterState.StopPromptCancellation := runningAdapterToken
    adapterPath := "__prompt-running-adapter__"
    adapterApp := {appStates: Map()}
    adapterApp.appStates.CaseSense := "Off"
    adapterApp.appStates[adapterPath] := runningAdapterState
    App := adapterApp
    AssertGuardRuntimePrompt(UpdateRunningState(adapterPath,
        runningAdapterState, runningAdapterState.Generation)
        && adapterCloseCalls == 1
        && runningAdapterToken.Cancelled
        && !runningAdapterState.StopPromptPending
        && !runningAdapterState.Pending
        && runningAdapterState.Phase == GuardPhase.Running,
        "运行态适配入口没有关闭恢复询问窗口")

    ; 同一份进程快照可能同时恢复多个目标。前一个目标调度失败时，
    ; 后一个目标仍必须保留自己的恢复任务。
    for purpose in ["Restart", "Verify"] {
        batchRuntime := {
            appStates: Map(),
            scheduler: WatchdogScheduler("", false),
            checkInterval: 2000
        }
        batchRuntime.appStates.CaseSense := "Off"
        failedPath := "C:\\batch-failed-" purpose ".exe"
        resumedPath := "C:\\batch-resumed-" purpose ".exe"
        failedSupervisor := FailingSnapshotResumeSupervisor()
        resumedSupervisor := TargetSupervisor()
        failedSupervisor.Scheduler := batchRuntime.scheduler
        resumedSupervisor.Scheduler := batchRuntime.scheduler
        failedSupervisor.Pending := true
        resumedSupervisor.Pending := true
        failedSupervisor.BeginSnapshotWait(purpose, 1, 10000)
        resumedSupervisor.BeginSnapshotWait(purpose, 1, 10000)
        batchRuntime.appStates[failedPath] := failedSupervisor
        batchRuntime.appStates[resumedPath] := resumedSupervisor
        batchRuntimeController := GuardRuntime(batchRuntime, {
            Log: SnapshotResumeTestLog,
            NormalizeTargetPath: SnapshotResumeTestNormalize
        })
        snapshotIndex := ProcessSnapshotIndex([], 100)
        AssertGuardRuntimePrompt(batchRuntimeController.OnSnapshotPublished(
            [], snapshotIndex), "单个目标恢复异常导致批次没有继续处理：" purpose)
        AssertGuardRuntimePrompt(!failedSupervisor.Pending
            && failedSupervisor.Phase == GuardPhase.Initializing,
            "恢复调度失败的目标没有回到可重试状态：" purpose)
        resumedTask := purpose == "Restart"
            ? resumedSupervisor.RestartTask : resumedSupervisor.VerifyTask
        AssertGuardRuntimePrompt(resumedSupervisor.Pending
            && resumedTask is TargetScheduledTask,
            "前一个目标恢复异常干扰了后一个目标的恢复：" purpose)
    }

    ; 批量手动结束必须一次性派发全部对象；每个对象的停止完成回调独立
    ; 收尾，不能因前面的对象占用工作门而让尾部对象永久保持 Pending。
    global App
    promptImagePath := "C:\Apps\Dock_64.exe"
    promptImageState := TargetSupervisor({Enabled: 1,
        StopPromptPending: true, Pending: true,
        StoppedEvidenceCreationTime: "20261107135400"})
    promptImagePid := DllCall("kernel32\GetCurrentProcessId", "UInt")
    promptImageIndex := ProcessSnapshotIndex([{
        pid: promptImagePid, name: "Dock_64.exe", exe: "",
        identity: "PROMPT-IMAGE-IDENTITY",
        creation: "20261107135458.000000+480"
    }], 100, true, (path) => StrLower(path),
        (pid) => pid == promptImagePid ? "PROMPT-IMAGE-IDENTITY" : "",
        (pid) => "")
    promptImageProbe := ProbeSpec(TargetProbeKind.ImagePath,
        promptImagePath)
    promptImageApp := {appStates: Map(),
        targetSpecsService: PromptImageTargetSpecsProvider(promptImageProbe),
        targetProbe: TargetProbe("", "", "", "",
            (path) => StrLower(path))}
    promptImageApp.appStates.CaseSense := "Off"
    promptImageApp.appStates[promptImagePath] := promptImageState
    App := promptImageApp
    promptImageObservation := ObserveTarget(promptImagePath,
        promptImageIndex)
    AssertGuardRuntimePrompt(promptImageObservation.IsRunning()
        && promptImageObservation.Source == "process-image-inferred",
        "恢复询问期间没有把停止基线传给镜像路径探测器")

    ; 初始化空闲阶段不应开启近期启动推断窗口，避免误绑刚启动的同名无关进程。
    idleImageState := TargetSupervisor({Enabled: 1})
    promptImageApp.appStates[promptImagePath] := idleImageState
    recentCreation := FormatTime(, "yyyyMMddHHmmss") ".000000+480"
    idleImageIndex := ProcessSnapshotIndex([{
        pid: promptImagePid, name: "Dock_64.exe", exe: "",
        identity: "PROMPT-IMAGE-IDENTITY",
        creation: recentCreation
    }], 100, true, (path) => StrLower(path),
        (pid) => pid == promptImagePid ? "PROMPT-IMAGE-IDENTITY" : "",
        (pid) => "")
    idleImageObservation := ObserveTarget(promptImagePath, idleImageIndex)
    AssertGuardRuntimePrompt(idleImageObservation.IsUnknown(),
        "初始化空闲阶段错误地把不可访问镜像路径推断为运行中")
    idleImageState.StopPromptPending := true
    AssertGuardRuntimePrompt(ObserveTarget(promptImagePath,
        idleImageIndex).IsUnknown(), "弹窗期间仅凭近期启动误判了同名进程")
    idleImageState.StoppedEvidenceTicks := GetTickCount64() - 120000
    if idleImageState.StoppedEvidenceTicks > 0 {
        delayedIndex := ProcessSnapshotIndex([{pid: promptImagePid,
            name: "Dock_64.exe", exe: "", identity: "PROMPT-IMAGE-IDENTITY",
            creation: DateAdd(A_Now, -60, "Seconds") ".000000+480"
        }], GetTickCount64(), true, "", (*) => "PROMPT-IMAGE-IDENTITY")
        AssertGuardRuntimePrompt(ObserveTarget(promptImagePath,
            delayedIndex).IsRunning(), "仅有停止采样时刻时漏掉了延迟恢复")
    }

    ; 带滞后时间戳的停止快照必须按证据年龄回拨停止基线，避免漏检快照后立即重启的进程。
    agedBaseline := runtimeController.BuildStoppedBaselineTime(105000, 102000)
    restartedTwoSecondsAgo := FormatTime(DateAdd(A_Now, -2, "Seconds"),
        "yyyyMMddHHmmss")
    AssertGuardRuntimePrompt(restartedTwoSecondsAgo >= agedBaseline,
        "滞后快照的停止基线没有覆盖快照采集后的重启窗口："
            restartedTwoSecondsAgo " < " agedBaseline)

    ; 命令行引号转义不得让盘符根目录末尾反斜杠吞掉闭合引号。
    quotedDriveCommand := "worker.exe " QuoteCommandLineArgument("C:\") " "
        . QuoteCommandLineArgument("D:\App Dir\") " tail"
    parsedDriveArgs := ProcessSnapshotIndex.ParseCommandLine(quotedDriveCommand)
    AssertGuardRuntimePrompt(parsedDriveArgs.Length == 4
        && parsedDriveArgs[2] == "C:\"
        && parsedDriveArgs[3] == "D:\App Dir\"
        && parsedDriveArgs[4] == "tail",
        "末尾带反斜杠的路径参数转义破坏了命令行分词")

    LocalizationService.Configure("zh-CN")
    AssertGuardRuntimePrompt(GetGuardActivationStatus(0) == "⏸️ 已暂停守护"
        && FormatMainStatusLabel(GetGuardActivationStatus(0)) == "已暂停守护",
        "已暂停条目的守护状态文案没有统一显示为已暂停守护")

    ; 停止询问弹窗挂起期间，即使后台快照缓存仍停留在重启前的旧停止快照，
    ; 下一轮监控也必须通过即时原生复核识别同程序/升级后重启并立即关闭弹窗。
    upgradeTestRoot := A_Temp "\watchdog-upgrade-prompt-"
        . DllCall("kernel32\GetCurrentProcessId", "UInt")
    oldVerDir := upgradeTestRoot "\app-1.0.0"
    newVerDir := upgradeTestRoot "\app-1.1.0"
    oldExePath := oldVerDir "\SuiteClient.exe"
    newExePath := newVerDir "\SuiteClient_64.exe"
    try {
        try DirDelete(upgradeTestRoot, true)
        DirCreate(oldVerDir)
        DirCreate(newVerDir)
        FileCopy(A_AhkPath, oldExePath, true)
        FileCopy(A_AhkPath, newExePath, true)
        liveTestPid := DllCall("kernel32\GetCurrentProcessId", "UInt")
        staleSnapshotIndex := ProcessSnapshotIndex([], 1000, true,
            GetCanonicalPath)
        mockInspector := UpgradePromptTestInspector(liveTestPid, newExePath,
            "01DC65A000000001", "SuiteClient_64.exe", 1)
        mockSnapshots := UpgradePromptTestSnapshots(staleSnapshotIndex)
        upgradeApp := {
            appStates: Map(),
            appOrder: [oldExePath],
            checkInterval: 2000,
            guardWorkGate: GuardWorkGate(),
            scheduler: WatchdogScheduler("", false),
            processInspector: mockInspector,
            processSnapshots: mockSnapshots,
            logMessages: [],
            logMaxEntries: 50,
            logRevision: 0
        }
        upgradeApp.appStates.CaseSense := "Off"
        upgradeApp.shortcutTargetResolver := ShortcutTargetResolver(
            mockSnapshots, {
                CanonicalPath: GetCanonicalPath,
                GetFileFingerprint: (*) => "FP",
                NormalizeTargetPath: NormalizeTargetPath,
                ReadShortcut: (*) => ShortcutDescriptor("")
            })
        upgradeApp.targetSpecsService := TargetSpecsService(
            upgradeApp.shortcutTargetResolver, NormalizeTargetPath)
        upgradeApp.targetIdentityService := TargetIdentityService(upgradeApp, {
            InvalidateRuntimeIdentity: (*) => true,
            Localize: Tr,
            Log: (*) => 0,
            Now: (*) => 2500,
            PathsEquivalent: PathsEquivalent
        })
        upgradeApp.targetProbe := TargetProbe(
            ObjBindMethod(mockSnapshots, "GetIndex"),
            ObjBindMethod(mockInspector, "CaptureNativeSnapshot"),
            ObjBindMethod(mockInspector, "GetImagePath"),
            ObjBindMethod(mockInspector, "GetCreationIdentity"),
            GetCanonicalPath)
        upgradeState := TargetSupervisor({
            Enabled: 1,
            Pending: true,
            StopPromptPending: true,
            StopPromptGeneration: 1,
            StoppedEvidenceCreationTime: "20261107135000"
        })
        upgradeState.TransitionTo(GuardPhase.WaitingRestart)
        promptAutoClosed := 0
        upgradeState.StopPromptCancellation := {
            Cancelled: false,
            CancelValue: "external-running",
            Close: (*) => promptAutoClosed++
        }
        upgradeApp.appStates[oldExePath] := upgradeState
        App := upgradeApp
        upgradeGuard := GuardRuntime(upgradeApp, {
            AdoptObservedTarget: AdoptObservedTargetIdentity,
            CanonicalizePath: GetCanonicalPath,
            ClearProcessIdentity: ClearStateProcessIdentity,
            GetTargetSpecs: ObjBindMethod(upgradeApp.targetSpecsService, "Get"),
            Localize: Tr,
            LocalizeDiagnostic: TrDiagnostic,
            Log: (*) => 0,
            LogSlow: (*) => 0,
            NormalizeTargetPath: NormalizeTargetPath,
            ObserveTarget: ObserveTarget,
            RefreshShortcutIdentity: ObjBindMethod(
                upgradeApp.targetIdentityService, "RefreshShortcut"),
            SaveApps: (*) => true,
            SetProcessIdentity: SetStateProcessIdentity,
            StateProcessIdentityIsValid: StateProcessIdentityIsValid,
            TargetReferenceExists: ObjBindMethod(
                upgradeApp.targetIdentityService, "TargetReferenceExists"),
            TargetSubjectExists: ObjBindMethod(
                upgradeApp.targetIdentityService, "TargetSubjectExists"),
            UpdateRunningState: UpdateRunningState,
            UpdateState: UpdateState
        })
        upgradeGuard.MonitorTick()
        upgradedSpecs := upgradeApp.targetSpecsService.Get(oldExePath,
            upgradeState)
        AssertGuardRuntimePrompt(promptAutoClosed == 1
            && !upgradeState.StopPromptPending
            && !upgradeState.Pending
            && upgradeState.Phase == GuardPhase.Running
            && upgradeState.PID == liveTestPid
            && PathsEquivalent(upgradeState.ActiveExecutablePath, newExePath)
            && PathsEquivalent(upgradedSpecs.Launch.TargetPath, newExePath)
            && PathsEquivalent(upgradedSpecs.Probe.TargetPath, newExePath)
            && mockSnapshots.FreshRequests >= 1,
            "滞后缓存快照下未能即时识别升级后的新进程并自动关闭停止询问弹窗")

        ; 定时器在监控持锁期间到期，必须让出执行权。旧快照无法确认路径，
        ; 实时快照确认后，迟到的弹窗任务不能再次等待用户。
        upgradeApp.guardRuntime := upgradeGuard
        upgradeState.PID := 0
        upgradeState.Pending := true
        upgradeState.StopPromptPending := true
        upgradeState.StopPromptTaskQueued := true
        upgradeState.StopPromptGeneration := upgradeState.Generation
        upgradeState.StopPromptCancellation := {Cancelled: false,
            Close: (*) => promptAutoClosed++}
        mockSnapshots.Index := ProcessSnapshotIndex([{pid: liveTestPid,
            name: "SuiteClient_64.exe", exe: "", identity: ""}],
            1000, true, GetCanonicalPath, (*) => "")
        AssertGuardRuntimePrompt(upgradeApp.guardWorkGate.TryEnter("monitor"),
            "无法模拟监控持锁")
        try {
            SetTimer(ShowRestartDecisionPrompt.Bind(oldExePath, upgradeState,
                upgradeState.Generation, "SuiteClient"), -1)
            Sleep(100)
            AssertGuardRuntimePrompt(upgradeState.StopPromptPending
                && upgradeState.StopPromptTaskQueued,
                "弹窗在监控持锁期间进入了阻塞等待")
        } finally upgradeApp.guardWorkGate.Leave()
        upgradeGuard.MonitorTick()
        Sleep(100)
        AssertGuardRuntimePrompt(promptAutoClosed == 2
            && !upgradeState.StopPromptPending && !upgradeState.Pending
            && upgradeState.PID == liveTestPid,
            "缓存身份未知时未用实时运行证据取消等待中的弹窗")

        ; WMI 时间戳绑定的受限句柄进程在后续轮询中必须保持有效身份，且询问期遇到
        ; 短暂未知观测时不得清除 StopPromptPending / Pending 挂起状态。
        upgradeApp.processInspector := UpgradePromptTestInspector(0, "", "",
            "", -1)
        currentProcName := ProcessGetName(liveTestPid)
        wmiBoundState := TargetSupervisor({Enabled: 1})
        wmiBoundPath := upgradeTestRoot "\" currentProcName
        upgradeApp.appStates[wmiBoundPath] := wmiBoundState
        SetStateProcessIdentity(wmiBoundState, liveTestPid,
            "20261205112746.000000+480")
        AssertGuardRuntimePrompt(StateProcessIdentityIsValid(wmiBoundPath,
            wmiBoundState),
            "WMI 创建时间绑定的句柄受限进程在后续轮询中被误判失效")

        uncertainPromptState := TargetSupervisor({
            Enabled: 1,
            Pending: true,
            StopPromptPending: true,
            StopPromptGeneration: 1
        })
        upgradeApp.appStates[oldExePath] := uncertainPromptState
        beforeFreshCount := mockSnapshots.FreshRequests
        upgradeGuard.HandleUncertainObservation(oldExePath,
            uncertainPromptState,
            ProcessObservation.Unknown(2600, "process-image",
                "同名进程的镜像路径不可用",
                ProcessObservationReason.InaccessibleImagePath))
        AssertGuardRuntimePrompt(uncertainPromptState.StopPromptPending
            && uncertainPromptState.Pending
            && mockSnapshots.FreshRequests > beforeFreshCount,
            "停止询问期间遇到短暂未知观测时错误清除了挂起标记或未请求刷新快照")
    } finally {
        try DirDelete(upgradeTestRoot, true)
    }

    batchApp := {appStates: Map(), guardWorkGate: GuardWorkGate(),
        targetProbe: BatchManualStopTestProbe(),
        targetSpecsService: BatchManualStopTestSpecs(),
        targetStopper: BatchManualStopTestStopper(),
        gracefulStopSeconds: 1, ctrlCWaitSeconds: 1,
        allowForceTerminate: false, logMessages: [], logMaxEntries: 100,
        logRevision: 0, shutdownStarted: false}
    batchApp.appStates.CaseSense := "Off"
    App := batchApp
    BatchManualStopTestStopper.Reset()
    batchStates := []
    Loop 13 {
        batchPath := "__batch-manual-stop-" A_Index "__"
        batchState := TargetSupervisor()
        batchState.Enabled := 0
        batchState.ManualStopRequested := true
        batchState.ManualStopGeneration := batchState.Generation
        batchState.Pending := true
        batchApp.appStates[batchPath] := batchState
        batchStates.Push({Path: batchPath, State: batchState,
            Generation: batchState.Generation})
    }
    for request in batchStates
        SetTimer(PerformManualStop.Bind(request.Path, request.State,
            request.Generation, 0), -1)
    Sleep(1500)
    AssertGuardRuntimePrompt(BatchManualStopTestStopper.Started == 13
        && BatchManualStopTestStopper.MaximumActive == 13,
        "批量结束没有同时进入全部 13 个停止任务（最大并发："
            BatchManualStopTestStopper.MaximumActive "）")
    for request in batchStates
        AssertGuardRuntimePrompt(!request.State.Pending
            && !request.State.ManualStopRequested
            && !request.State.ManualStopInProgress
            && !request.State.ManualStopPID
            && request.State.ManualStopCreationIdentity == "",
            "批量结束的尾部对象没有完成独立收尾：" request.Path)

    ; 完成收尾不应因为其它后台任务暂时持有工作门而重新依赖定时器。
    busyPath := "__batch-manual-stop-gate-busy__"
    busyState := TargetSupervisor({Enabled: 0, Pending: true,
        ManualStopRequested: true,
        ManualStopGeneration: 1, ManualStopPID: 12345,
        ManualStopCreationIdentity: "BATCH-TEST-ID"})
    batchApp.appStates[busyPath] := busyState
    AssertGuardRuntimePrompt(batchApp.guardWorkGate.TryEnter("test-blocker"),
        "无法建立停止完成工作门竞争测试")
    CompleteManualStopAfterStop(busyPath, busyState, 1, 12345,
        "BATCH-TEST-ID", TargetStopResult(true,
            TargetStopStage.AlreadyStopped))
    batchApp.guardWorkGate.Leave()
    AssertGuardRuntimePrompt(!busyState.Pending
        && !busyState.ManualStopRequested
        && !busyState.ManualStopInProgress,
        "工作门竞争导致停止完成收尾被延迟")
}
