; 核心守护运行时协调器。
; 它把定时检查、进程探测、重新启动和界面状态投影串到每个目标控制器上；
; 所有异步结果都必须验证控制器实例、代际和任务槽，过期回调不能修改新状态。

class GuardRuntime {
    __New(runtime, callbacks) {
        this.Runtime := runtime
        this.Callbacks := callbacks
        this.CachedSnapshotIndex := ""
        this.SnapshotWaitTimeoutMs := 10000
        ; 启动入口可能先创建一个短命中间进程，再异步转交给真正目标。首次稳定性
        ; 检查只取得“已停止”时再复核一次，避免把正常但稍慢的转交误算为启动失败；
        ; 两次检查仍停止则立即回到原有阶梯重试，不无限延长失败判定。
        this.LaunchVerificationDelayMs := 1500
        this.LaunchVerificationRetryDelayMs := 1000
        this.LaunchStoppedEvidenceRequired := 2
        this.TargetErrorLogTicks := Map()
        this.TargetErrorLogTicks.CaseSense := "Off"
        this.UncertainObservationLogTicks := Map()
        this.UncertainObservationLogTicks.CaseSense := "Off"
        this.UncertainObservationLogKeys := Map()
        this.UncertainObservationLogKeys.CaseSense := "Off"
        this.UncertainObservationLogRepeatMs := 30000
        this.Running := false
        this.Stopped := false
        this.MonitorTimer := ObjBindMethod(this, "MonitorTick")
    }

    Start() {
        if this.Running || this.Stopped
            return false
        this.Running := true
        try {
            if this.Runtime.HasOwnProp("targetRelocationService")
                && !this.Runtime.targetRelocationService.Start()
                this.Log(this.Text("守护目标内容迁移识别服务未能启动。"))
            SetTimer(this.MonitorTimer, this.Runtime.checkInterval)
            ; 先完成一次同步观测，锁定“小助手进程启动后”的真实目标状态；
            ; 避免目标在首个定时周期前退出而被误当作启动时未运行。
            this.MonitorTick()
            return true
        } catch {
            try SetTimer(this.MonitorTimer, 0)
            this.Running := false
            throw
        }
    }

    RestartMonitorTimer() {
        try SetTimer(this.MonitorTimer, 0)
        if this.Running && !this.Stopped
            SetTimer(this.MonitorTimer, this.Runtime.checkInterval)
    }

    Shutdown(*) {
        if this.Stopped
            return
        this.Stopped := true
        this.Running := false
        try SetTimer(this.MonitorTimer, 0)
        if this.Runtime.HasOwnProp("targetRelocationService")
            try this.Runtime.targetRelocationService.Shutdown()
        for _, stateObj in this.Runtime.appStates
            try stateObj.CancelScheduledTasks()
        if this.Runtime.scheduler is WatchdogScheduler
            try this.Runtime.scheduler.Shutdown()
    }

    OnSnapshotPublished(snapshot, snapshotIndex) {
        if this.Stopped || !(snapshotIndex is ProcessSnapshotIndex)
            return false
        nowTicks := this.Now()
        resumed := false
        for path, stateObj in this.Runtime.appStates {
            if !stateObj.Enabled || stateObj.RelocationPending
                || !stateObj.IsSnapshotWaitCurrent()
                || snapshotIndex.RequestTicks
                    < stateObj.SnapshotRequestTicks {
                continue
            }
            try {
                purpose := stateObj.SnapshotWaitPurpose
                notBeforeTicks := stateObj.SnapshotNotBeforeTicks
                stateObj.ClearSnapshotCoordination()
                delayMs := Max(1, notBeforeTicks - nowTicks)
                task := purpose == "Restart"
                    ? this.ScheduleRestartFor(path, stateObj, delayMs)
                    : this.ScheduleVerificationFor(path, stateObj, delayMs)
                if !(task is TargetScheduledTask) {
                    this.RecoverSnapshotResumeFailure(path, stateObj,
                        Error("未能安排快照恢复任务"))
                    continue
                }
                if !stateObj.StoreSnapshotEvidence(purpose, snapshotIndex)
                    throw Error("无法保存快照恢复证据")
                stateObj.TargetStartTicks := 0
                resumed := true
            } catch as snapshotResumeError {
                ; 快照可能同时唤醒多个目标；单个目标的调度或状态异常
                ; 只能回收自身状态，不能中止后续目标的恢复。
                this.RecoverSnapshotResumeFailure(path, stateObj,
                    snapshotResumeError)
            }
        }
        return resumed
    }

    RecoverSnapshotResumeFailure(path, stateObj, resumeError) {
        if !this.IsSupervisorCurrent(path, stateObj)
            return false
        try {
            stateObj.CancelScheduledTasks()
            stateObj.Pending := false
            stateObj.TargetStartTicks := 0
            stateObj.IsRestarting := false
            if stateObj.Enabled {
                stateObj.TransitionTo(GuardPhase.Initializing)
                try this.UpdateState(path, stateObj,
                    this.Text("初始化..."), GuardStatusKind.Initializing)
            } else {
                stateObj.TransitionTo(GuardPhase.Paused)
            }
        } catch as recoveryError {
            try this.LogTargetMonitorError(path, recoveryError)
        }
        try this.LogTargetMonitorError(path, resumeError)
        return true
    }

    HandleTaskError(taskError, task) {
        taskKind := task is TargetScheduledTask ? task.Kind : "Unknown"
        this.Log(this.Text("后台调度任务异常（{1}）：{2}",
            taskKind, this.DiagnosticText(taskError.Message)))
        if this.Stopped || !(task is TargetScheduledTask)
            return
        stateObj := task.Owner
        path := this.NormalizePath(task.Path)
        if !(stateObj is TargetSupervisor)
            || !this.IsSupervisorCurrent(path, stateObj, task.Generation) {
            return
        }
        ; 回调可能在消费任务槽后才异常。统一作废同代任务和快照证据，
        ; 清除 Pending 后交给下一轮监控重新核对，避免该目标永久失去守护。
        stateObj.CancelScheduledTasks()
        stateObj.Pending := false
        stateObj.TargetStartTicks := 0
        stateObj.IsRestarting := false
        if !stateObj.Enabled {
            stateObj.TransitionTo(GuardPhase.Paused)
            return
        }
        stateObj.TransitionTo(GuardPhase.Initializing)
        this.UpdateState(path, stateObj, this.Text("初始化..."),
            GuardStatusKind.Initializing)
    }

    IsSupervisorCurrent(path, expectedSupervisor,
        expectedGeneration := 0) {
        path := this.NormalizePath(path)
        return expectedSupervisor is TargetSupervisor
            && this.Runtime.appStates.Has(path)
            && this.Runtime.appStates[path] == expectedSupervisor
            && (!expectedGeneration
                || expectedSupervisor.Generation == expectedGeneration)
    }

    IsScheduledTaskCurrent(path, expectedSupervisor, task,
        expectedKind) {
        return this.IsSupervisorCurrent(path, expectedSupervisor,
            task is TargetScheduledTask ? task.Generation : -1)
            && expectedSupervisor.IsScheduledTaskCurrent(task, expectedKind)
    }

    ScheduleRestart(path, delayMs, phase := "",
        expectedSupervisor := "") {
        if this.Stopped
            return ""
        previousCritical := A_IsCritical
        Critical("On")
        try {
            path := this.NormalizePath(path)
            if !this.Runtime.appStates.Has(path)
                return ""
            stateObj := this.Runtime.appStates[path]
            if (expectedSupervisor is TargetSupervisor
                && stateObj != expectedSupervisor) {
                return ""
            }
            if !stateObj.Enabled
                return ""
            if stateObj.RelocationPending
                return ""
            return stateObj.ScheduleRestart(path,
                ObjBindMethod(this, "Restart"), delayMs, this.Now(), phase)
        } finally {
            Critical(previousCritical ? previousCritical : "Off")
        }
    }

    ScheduleRestartFor(path, expectedSupervisor, delayMs,
        phase := "") {
        return this.ScheduleRestart(path, delayMs, phase,
            expectedSupervisor)
    }

    RequestRestartDecision(path, stateObj, targetName) {
        if !this.Callbacks.HasOwnProp("PromptRestartDecision")
            || !IsObject(this.Callbacks.PromptRestartDecision)
            return false
        try return !!this.Callbacks.PromptRestartDecision.Call(path,
            stateObj, stateObj.Generation, targetName)
        catch as promptError {
            this.Log(this.Text("恢复选择弹窗创建失败：{1}",
                this.DiagnosticText(promptError.Message)))
            return false
        }
    }

    ScheduleVerification(path, delayMs, expectedSupervisor := "") {
        if this.Stopped
            return ""
        previousCritical := A_IsCritical
        Critical("On")
        try {
            path := this.NormalizePath(path)
            if !this.Runtime.appStates.Has(path)
                return ""
            stateObj := this.Runtime.appStates[path]
            if (expectedSupervisor is TargetSupervisor
                && stateObj != expectedSupervisor) {
                return ""
            }
            if !stateObj.Enabled
                return ""
            if stateObj.RelocationPending
                return ""
            return stateObj.ScheduleVerification(path,
                ObjBindMethod(this, "Verify"), delayMs)
        } finally {
            Critical(previousCritical ? previousCritical : "Off")
        }
    }

    ScheduleVerificationFor(path, expectedSupervisor, delayMs) {
        return this.ScheduleVerification(path, delayMs,
            expectedSupervisor)
    }

    MonitorTick() {
        if this.Stopped
            return
        if !this.Runtime.guardWorkGate.TryEnter("GuardMonitorTick")
            return
        loopStartedTicks := 0
        try {
            loopStartedTicks := this.Now()
            nowTicks := this.Now()
            orderedPaths := this.Runtime.appOrder.Clone()
            needSnapshot := false
            for path in orderedPaths {
                if !this.Runtime.appStates.Has(path)
                    continue
                stateObj := this.Runtime.appStates[path]
                if !stateObj.Enabled || stateObj.OneShot
                    || stateObj.RelocationPending
                    continue
                try {
                    this.RecoverOrphanedPending(path, stateObj)
                    ; 等待“每次恢复前询问”时 Pending 只是表示询问会话存活；
                    ; 仍必须继续探测目标，以便外部恢复运行后自动关闭询问窗口。
                    if stateObj.Pending && !stateObj.StopPromptPending
                        continue
                    ; 快捷方式的真实目标可能在应用升级后发生变化。旧版本曾把
                    ; 安装目录中的 Windows 服务保存为驻留身份，必须在使用缓存
                    ; PID 之前重新核对 LNK，才能及时纠正这类过期身份。
                    SplitPath(path, , , &preflightExtension)
                    preflightShortcut := StrLower(preflightExtension) == "lnk"
                    autoShortcut := preflightShortcut
                        && (!stateObj.HasOwnProp("ResolvedTargetManual")
                            || !stateObj.ResolvedTargetManual)
                    if autoShortcut {
                        forceShortcutRefresh := !stateObj.HasOwnProp(
                            "ShortcutPreflightChecked")
                            || !stateObj.ShortcutPreflightChecked
                        stateObj.ShortcutPreflightChecked := true
                        if this.InvokeRefreshShortcutIdentity(path, stateObj,
                            forceShortcutRefresh) {
                            if this.Callbacks.HasOwnProp("SaveApps")
                                this.Callbacks.SaveApps.Call()
                        }
                    }
                    hasLivePid := this.Callbacks.StateProcessIdentityIsValid
                        .Call(path, stateObj)
                    targetRefExists := !InStr(path, "\")
                        || !this.Callbacks.HasOwnProp("TargetReferenceExists")
                        || this.Callbacks.TargetReferenceExists.Call(path,
                            stateObj)
                    if (InStr(path, "\") && !hasLivePid && !targetRefExists
                        && stateObj.MissingSinceTicks > 0
                        && !stateObj.StopPromptPending
                        && stateObj.Phase != GuardPhase.SuspectedStopped
                        && stateObj.Phase != GuardPhase.Running) {
                        continue
                    }
                    if (InStr(path, "\") && !hasLivePid) {
                        needSnapshot := true
                        break
                    }
                } catch as targetScanFailure {
                    this.LogTargetMonitorError(path, targetScanFailure)
                }
            }

            if needSnapshot {
                this.CachedSnapshotIndex := this.Runtime.processSnapshots
                    .GetIndex()
                if !(this.CachedSnapshotIndex is ProcessSnapshotIndex)
                    this.CachedSnapshotIndex :=
                        this.BuildNativeFallbackSnapshotIndex(orderedPaths)
                snapshotReady := this.CachedSnapshotIndex
                    is ProcessSnapshotIndex
            } else {
                this.CachedSnapshotIndex := ""
                snapshotReady := true
                this.Runtime.processSnapshots.Pump()
            }
            canValidateWithSnapshot := needSnapshot && snapshotReady
            liveNativeFallbackIndex := ""
            liveNativeFallbackBuilt := false

            for path in orderedPaths {
                if !this.Runtime.appStates.Has(path)
                    continue
                stateObj := this.Runtime.appStates[path]
                if !stateObj.Enabled
                    continue
                if stateObj.RelocationPending
                    continue

                try {
                ; 询问会话不能沿用普通启动 Pending 的跳过规则；它需要继续
                ; 经过下面的进程探测。仍未运行时在证据处理前直接保持等待，
                ; 防止每个轮询周期重新累计停止证据并重复安排弹窗。
                if stateObj.Pending && !stateObj.StopPromptPending
                    continue

                if stateObj.OneShot {
                    if (InStr(path, "\")
                        && !this.Callbacks.TargetReferenceExists.Call(path,
                            stateObj)) {
                        stateObj.TransitionTo(GuardPhase.Exhausted)
                        this.UpdateState(path, stateObj,
                            this.Text("❌ 目标不存在"),
                            GuardStatusKind.TargetMissing)
                        stateObj.Pending := false
                        continue
                    }
                    if (stateObj.Phase == GuardPhase.Initializing
                        || stateObj.Phase == GuardPhase.Exhausted) {
                        this.UpdateState(path, stateObj,
                            this.Text("初始化..."),
                            GuardStatusKind.Initializing)
                        stateObj.Pending := true
                        this.RestartCore(path)
                    }
                    continue
                }

                SplitPath(path, &targetName, , &extension)
                isScript := RegExMatch(extension,
                    "i)^(ahk|py|pyw|js|vbs|vbe|wsf|ps1|bat|cmd|rb|pl|php|lua|jar|sh|bash)$")
                missingState := isScript
                    ? this.Text("❌ 脚本不存在")
                    : this.Text("❌ 程序不存在")
                missingStatusKind := isScript
                    ? GuardStatusKind.ScriptMissing
                    : GuardStatusKind.ProgramMissing
                targetSubjectExists := !InStr(path, "\")
                    || this.Callbacks.TargetSubjectExists.Call(path, stateObj)

                ; 文件内容身份与进程是否仍在运行相互独立。目标移动后，旧进程
                ; 可能继续存活，因此先启动内容迁移识别；未找到候选时仍允许一份
                ; 确定的运行证据覆盖缺失状态。
                if (!targetSubjectExists
                    && this.TryDetectTargetRelocation(path, stateObj)) {
                    continue
                }

                hasLiveIdentity := this.Callbacks
                    .StateProcessIdentityIsValid.Call(path, stateObj)
                if (InStr(path, "\") && !snapshotReady
                    && !hasLiveIdentity) {
                    if !targetSubjectExists
                        this.HandleMissingTarget(path, stateObj,
                            missingState, missingStatusKind)
                    else
                        this.HandleUncertainObservation(path, stateObj,
                            ProcessObservation.Unknown(this.Now(),
                                "process-snapshot", "后台进程快照暂不可用",
                                ProcessObservationReason.SnapshotUnavailable))
                    continue
                }

                if (StrLower(extension) == "lnk"
                    && (!stateObj.ResolvedTarget
                        || !FileExist(stateObj.ResolvedTarget))
                    && this.InvokeRefreshShortcutIdentity(path, stateObj,
                        false, 2000)) {
                    if this.Callbacks.HasOwnProp("SaveApps")
                        this.Callbacks.SaveApps.Call()
                    targetSubjectExists := !InStr(path, "\")
                        || this.Callbacks.TargetSubjectExists.Call(path,
                            stateObj)
                }
                if targetSubjectExists {
                    this.ObserveAvailableRelocationTarget(path, stateObj)
                    stateObj.MissingSinceTicks := 0
                }
                observationGeneration := stateObj.Generation
                targetObservation := hasLiveIdentity
                    ? ProcessObservation.Running(stateObj.PID,
                        stateObj.PIDCreationIdentity, nowTicks,
                        "cached-identity")
                    : this.Callbacks.ObserveTarget.Call(path,
                        this.CachedSnapshotIndex)
                if !this.IsSupervisorCurrent(path, stateObj,
                    observationGeneration)
                    continue
                if (!hasLiveIdentity && (targetObservation.IsStopped()
                    || (stateObj.StopPromptPending && targetObservation.IsUnknown()))
                    && this.CachedSnapshotIndex is ProcessSnapshotIndex
                    && this.CachedSnapshotIndex.CapturedAtTicks
                        < loopStartedTicks) {
                    if this.IsImagePathTarget(path, stateObj) {
                        if !liveNativeFallbackBuilt {
                            liveNativeFallbackBuilt := true
                            liveNativeFallbackIndex :=
                                this.BuildNativeFallbackSnapshotIndex(
                                    orderedPaths)
                        }
                        if liveNativeFallbackIndex is ProcessSnapshotIndex {
                            liveObservation := this.Callbacks.ObserveTarget
                                .Call(path, liveNativeFallbackIndex)
                            if !this.IsSupervisorCurrent(path, stateObj,
                                observationGeneration)
                                continue
                            ; 未知快照只能由明确运行证据覆盖，不能降为停止。
                            if liveObservation.IsRunning()
                                || (targetObservation.IsStopped()
                                    && liveObservation.IsUnknown()) {
                                targetObservation := liveObservation
                                this.RequestFreshSnapshotIfSupported()
                            }
                        }
                    } else if stateObj.StopPromptPending
                        && loopStartedTicks
                            - this.CachedSnapshotIndex.CapturedAtTicks
                            >= this.GetCheckIntervalMs() {
                        this.RequestFreshSnapshotIfSupported()
                    }
                }
                if targetObservation.IsUnknown() {
                    if !targetSubjectExists
                        this.HandleMissingTarget(path, stateObj,
                            missingState, missingStatusKind)
                    else
                        this.HandleUncertainObservation(path, stateObj,
                            targetObservation)
                    continue
                }
                stateObj.UncertainObservationCount := 0
                isRunning := targetObservation.IsRunning()
                    ? targetObservation.PID : 0
                if isRunning {
                    this.ApplyRunningObservationIdentity(path, stateObj,
                        targetObservation)
                } else {
                    this.Callbacks.ClearProcessIdentity.Call(stateObj)
                }

                if (!isRunning && StrLower(extension) == "lnk"
                    && this.InvokeRefreshShortcutIdentity(path, stateObj,
                        false, 2000)) {
                    if this.Callbacks.HasOwnProp("SaveApps")
                        this.Callbacks.SaveApps.Call()
                    targetSubjectExists := !InStr(path, "\")
                        || this.Callbacks.TargetSubjectExists.Call(path,
                            stateObj)
                    if targetSubjectExists {
                        this.ObserveAvailableRelocationTarget(path, stateObj)
                        stateObj.MissingSinceTicks := 0
                    }
                    observationGeneration := stateObj.Generation
                    activeSnapshot := liveNativeFallbackIndex
                        is ProcessSnapshotIndex
                        ? liveNativeFallbackIndex : this.CachedSnapshotIndex
                    targetObservation := this.Callbacks.ObserveTarget.Call(
                        path, activeSnapshot)
                    if !this.IsSupervisorCurrent(path, stateObj,
                        observationGeneration)
                        continue
                    if targetObservation.IsUnknown() {
                        if !targetSubjectExists
                            this.HandleMissingTarget(path, stateObj,
                                missingState, missingStatusKind)
                        else
                            this.HandleUncertainObservation(path, stateObj,
                                targetObservation)
                        continue
                    }
                    isRunning := targetObservation.IsRunning()
                        ? targetObservation.PID : 0
                    if isRunning {
                        this.ApplyRunningObservationIdentity(path, stateObj,
                            targetObservation)
                    }
                }

                ; 首次得到确定的运行/停止证据时锁定本次小助手生命周期的基线。
                ; 快照未知、目标缺失和快捷方式重解析失败均在此之前继续处理，
                ; 不应把它们误记为“启动时已停止”。
                ; 目标路径缺失时的“停止”只是缺失证据，不能把它锁定为
                ; 小助手启动时的真实状态；运行证据本身始终足以建立基线。
                if isRunning || targetSubjectExists
                    stateObj.CaptureStartupObservation(!!isRunning)

                if isRunning {
                    this.Callbacks.UpdateRunningState.Call(path, stateObj,
                        observationGeneration)
                    stateObj.FailCount := 0
                    continue
                }

                if !targetSubjectExists {
                    this.HandleMissingTarget(path, stateObj, missingState,
                        missingStatusKind)
                    continue
                }

                if stateObj.StopPromptPending
                    continue

                if (stateObj.Phase != GuardPhase.SuspectedStopped) {
                    stoppedEvidenceTicks := targetObservation.CapturedAtTicks
                        ? targetObservation.CapturedAtTicks : nowTicks
                    stateObj.StoppedEvidenceTicks := stoppedEvidenceTicks
                    stateObj.StoppedEvidenceCreationTime :=
                        this.BuildStoppedBaselineTime(nowTicks,
                            stoppedEvidenceTicks)
                    stateObj.TransitionTo(GuardPhase.SuspectedStopped)
                    this.UpdateState(path, stateObj,
                        this.Text("⚠️ 疑似停止"),
                        GuardStatusKind.SuspectedStop)
                } else {
                    stoppedEvidenceTicks := targetObservation.CapturedAtTicks
                        ? targetObservation.CapturedAtTicks : nowTicks
                    if (stateObj.StoppedEvidenceTicks
                        && stoppedEvidenceTicks
                            <= stateObj.StoppedEvidenceTicks) {
                        continue
                    }
                    stateObj.StoppedEvidenceTicks := stoppedEvidenceTicks
                    if this.ShouldPromptAfterConfirmedStop(stateObj) {
                        stateObj.StopPromptPending := true
                        stateObj.StopPromptGeneration := stateObj.Generation
                        stateObj.Pending := true
                        stateObj.TargetStartTicks := 0
                        stateObj.TransitionTo(GuardPhase.WaitingRestart)
                        this.UpdateState(path, stateObj,
                            this.Text("🔔 等待恢复选择..."),
                            GuardStatusKind.StartCountdown)
                        this.Log(this.Text("检测到进程停止，等待恢复选择：{1}",
                            targetName))
                        if this.RequestRestartDecision(path, stateObj,
                            targetName)
                            continue
                        stateObj.StopPromptPending := false
                        stateObj.StopPromptGeneration := 0
                        stateObj.Pending := false
                    }
                    this.UpdateState(path, stateObj,
                        this.Text("⚠️ 疑似停止"),
                        GuardStatusKind.SuspectedStop)
                    this.Log(this.Text("检测到进程停止，准备重启：{1}（将在 {2} 秒后启动）",
                        targetName,
                        this.Runtime.retryDelayArray[1] / 1000))
                    this.ScheduleRestartFor(path, stateObj,
                        this.Runtime.retryDelayArray[1])
                }
                } catch as targetMonitorFailure {
                    this.LogTargetMonitorError(path, targetMonitorFailure)
                }
            }
        } catch as monitorError {
            try this.Log(this.Text("主进程监控异常：{1}",
                this.DiagnosticText(monitorError.Message)))
        } finally {
            this.Runtime.guardWorkGate.Leave()
            if loopStartedTicks
                this.Callbacks.LogSlow.Call("主进程监控", loopStartedTicks)
        }
    }

    CanOperationContinue(path, stateObj, generation) {
        return this.IsSupervisorCurrent(path, stateObj, generation)
            && stateObj.Enabled
            && !stateObj.RelocationPending
    }

    BuildStoppedBaselineTime(nowTicks, evidenceTicks) {
        return GuardRuntime.StoppedBaselineTime(nowTicks, evidenceTicks)
    }

    static StoppedBaselineTime(nowTicks, evidenceTicks) {
        elapsedMs := evidenceTicks > 0 && nowTicks > evidenceTicks
            ? nowTicks - evidenceTicks : 0
        offsetSeconds := Ceil(elapsedMs / 1000) + 1
        return FormatTime(DateAdd(A_Now, -offsetSeconds, "Seconds"),
            "yyyyMMddHHmmss")
    }

    ShouldPromptAfterConfirmedStop(stateObj) {
        try stopCount := Integer(stateObj.StopCountSinceGuardReset) + 1
        catch
            stopCount := 1
        stateObj.StopCountSinceGuardReset := Max(1, stopCount)
        if !stateObj.HasOwnProp("AskBeforeRestart")
            || !stateObj.AskBeforeRestart
            return false
        ; 守护对象启动时已在运行，第一次确认停止就需要用户决定；
        ; 启动时未运行时允许第一次恢复直接执行，之后每次确认停止都进入
        ; 询问。旧版停止次数配置仍保留读取兼容，但不再影响这一例外机制。
        firstConfirmedStop := !stateObj.HasOwnProp(
            "FirstConfirmedStopObserved")
            || !stateObj.FirstConfirmedStopObserved
        stateObj.FirstConfirmedStopObserved := true
        if firstConfirmedStop
            return stateObj.HasOwnProp("StartupObservationCaptured")
                && stateObj.StartupObservationCaptured
                && stateObj.StartupObservedRunning
        return true
    }

    ObserveAvailableRelocationTarget(path, stateObj) {
        if !this.Runtime.HasOwnProp("targetRelocationService")
            return false
        return this.Runtime.targetRelocationService.ObserveAvailable(path,
            stateObj)
    }

    TryDetectTargetRelocation(path, stateObj) {
        if !this.Runtime.HasOwnProp("targetRelocationService")
            return false
        return this.Runtime.targetRelocationService.TryDetect(path, stateObj)
    }

    HandleMissingTarget(path, stateObj, statusText, statusKind) {
        stateObj.CancelScheduledTasks(false)
        stateObj.Pending := false
        stateObj.TargetStartTicks := 0
        if !stateObj.MissingSinceTicks
            stateObj.MissingSinceTicks := this.Now()
        stateObj.TransitionTo(GuardPhase.Exhausted)
        this.UpdateState(path, stateObj, statusText, statusKind)
        return true
    }

    BuildNativeFallbackSnapshotIndex(orderedPaths) {
        if !this.Runtime.HasOwnProp("processInspector")
            || !IsObject(this.Runtime.processInspector)
            || !this.Callbacks.HasOwnProp("GetTargetSpecs")
            || !IsObject(this.Callbacks.GetTargetSpecs) {
            return ""
        }
        wantedNames := Map()
        wantedNames.CaseSense := "Off"
        wantedStems := Map()
        wantedStems.CaseSense := "Off"
        for path in orderedPaths {
            if !this.Runtime.appStates.Has(path)
                continue
            stateObj := this.Runtime.appStates[path]
            if !stateObj.Enabled
                continue
            try fallbackSpecs := this.Callbacks.GetTargetSpecs.Call(path,
                stateObj)
            catch
                continue
            if !IsObject(fallbackSpecs) || !fallbackSpecs.HasOwnProp("Probe")
                || fallbackSpecs.Probe.Kind != TargetProbeKind.ImagePath {
                continue
            }
            SplitPath(fallbackSpecs.Probe.TargetPath, &targetName)
            if targetName != "" {
                wantedNames[targetName] := true
                stem := ProcessSnapshotIndex.NormalizeExecutableFamilyStem(
                    targetName)
                if stem != ""
                    wantedStems[stem] := true
            }
        }
        if !wantedNames.Count
            return ""
        try snapshotResult := this.Runtime.processInspector
            .CaptureNativeSnapshot()
        catch
            return ""
        if !IsObject(snapshotResult) || !snapshotResult.HasOwnProp("Ready")
            || !snapshotResult.Ready
            || !snapshotResult.HasOwnProp("Processes")
            || Type(snapshotResult.Processes) != "Array" {
            return ""
        }
        capturedAtTicks := snapshotResult.HasOwnProp("CapturedAtTicks")
            ? snapshotResult.CapturedAtTicks : this.Now()
        fallbackProcesses := []
        for processInfo in snapshotResult.Processes {
            if !IsObject(processInfo) || !processInfo.HasOwnProp("name") {
                continue
            }
            exactWanted := wantedNames.Has(processInfo.name)
            stemWanted := false
            if !exactWanted && wantedStems.Count {
                processStem := ProcessSnapshotIndex
                    .NormalizeExecutableFamilyStem(processInfo.name)
                stemWanted := processStem != ""
                    && wantedStems.Has(processStem)
            }
            if !exactWanted && !stemWanted
                continue
            copiedProcess := ProcessSnapshotIndex.CopyProcessInfo(processInfo)
            copiedProcess.exe := this.Runtime.processInspector.GetImagePath(
                copiedProcess.pid)
            copiedProcess.identity := this.Runtime.processInspector
                .GetCreationIdentity(copiedProcess.pid)
            copiedProcess.observedTicks := capturedAtTicks
            fallbackProcesses.Push(copiedProcess)
        }
        canonicalizeCallback := this.Callbacks.HasOwnProp("CanonicalizePath")
            && IsObject(this.Callbacks.CanonicalizePath)
            ? this.Callbacks.CanonicalizePath : ""
        return ProcessSnapshotIndex(fallbackProcesses, capturedAtTicks,
            false, canonicalizeCallback,
            ObjBindMethod(this.Runtime.processInspector,
                "GetCreationIdentity"),
            ObjBindMethod(this.Runtime.processInspector, "GetImagePath"))
    }

    IsImagePathTarget(path, stateObj) {
        if !this.Callbacks.HasOwnProp("GetTargetSpecs")
            || !IsObject(this.Callbacks.GetTargetSpecs) {
            SplitPath(path, , , &ext)
            return RegExMatch(ext, "i)^(?:exe|com)$") != 0
        }
        try {
            specs := this.Callbacks.GetTargetSpecs.Call(path, stateObj)
            return IsObject(specs) && specs.HasOwnProp("Probe")
                && specs.Probe.Kind == TargetProbeKind.ImagePath
        } catch {
            return false
        }
    }

    GetCheckIntervalMs() {
        if this.Runtime.HasOwnProp("checkInterval")
            && this.Runtime.checkInterval > 0
            return this.Runtime.checkInterval
        return 2000
    }

    RequestFreshSnapshotIfSupported() {
        if !this.Runtime.HasOwnProp("processSnapshots")
            || !IsObject(this.Runtime.processSnapshots)
            return 0
        try {
            if HasMethod(this.Runtime.processSnapshots, "RequestMonitorRefresh")
                return this.Runtime.processSnapshots.RequestMonitorRefresh()
            if this.Runtime.processSnapshots.HasProp("RequestFresh")
                return this.Runtime.processSnapshots.RequestFresh()
        } catch {
        }
        return 0
    }

    InvokeRefreshShortcutIdentity(path, stateObj, force := false,
        minIntervalMs := 0) {
        if !this.Callbacks.HasOwnProp("RefreshShortcutIdentity")
            || !IsObject(this.Callbacks.RefreshShortcutIdentity)
            return false
        refreshCallback := this.Callbacks.RefreshShortcutIdentity
        if minIntervalMs > 0 && refreshCallback.HasProp("MaxParams")
            && (refreshCallback.IsVariadic
                || refreshCallback.MaxParams >= 4) {
            return refreshCallback.Call(path, stateObj, force, minIntervalMs)
        }
        if refreshCallback.HasProp("MaxParams")
            && (refreshCallback.IsVariadic
                || refreshCallback.MaxParams >= 3) {
            return refreshCallback.Call(path, stateObj, force)
        }
        return refreshCallback.Call(path, stateObj)
    }

    ApplyRunningObservationIdentity(path, stateObj, observation) {
        observedImagePath := IsObject(observation)
            && observation.HasOwnProp("ImagePath")
            ? observation.ImagePath : ""
        if observedImagePath != ""
            && this.Callbacks.HasOwnProp("AdoptObservedTarget")
            && IsObject(this.Callbacks.AdoptObservedTarget) {
            try this.Callbacks.AdoptObservedTarget.Call(path, stateObj,
                observedImagePath)
        }
        stateObj.MissingSinceTicks := 0
        stateObj.StoppedEvidenceTicks := 0
        stateObj.StoppedEvidenceCreationTime := ""
        if !this.Callbacks.HasOwnProp("SetProcessIdentity")
            || !IsObject(this.Callbacks.SetProcessIdentity)
            return
        setCallback := this.Callbacks.SetProcessIdentity
        if setCallback.HasProp("MaxParams")
            && (setCallback.IsVariadic || setCallback.MaxParams >= 4) {
            setCallback.Call(stateObj, observation.PID,
                observation.CreationIdentity, observedImagePath)
        } else {
            setCallback.Call(stateObj, observation.PID,
                observation.CreationIdentity)
        }
    }

    RecoverOrphanedPending(path, stateObj) {
        if !stateObj.Pending
            return false
        ; 等待用户选择时 Pending 没有重启/验证任务，这是有效的挂起状态，
        ; 不能被当作孤立任务回收，否则下一轮监控会再次弹出相同询问。
        if stateObj.HasOwnProp("StopPromptPending")
            && stateObj.StopPromptPending
            return false
        if stateObj.ManualRestartRequested
            || stateObj.ManualStopRequested || stateObj.IsRestarting {
            return false
        }
        hasRestartTask := stateObj.RestartTask is TargetScheduledTask
            && stateObj.IsScheduledTaskCurrent(stateObj.RestartTask,
                "Restart")
        hasVerifyTask := stateObj.VerifyTask is TargetScheduledTask
            && stateObj.IsScheduledTaskCurrent(stateObj.VerifyTask,
                "Verify")
        if hasRestartTask || hasVerifyTask
            return false
        stateObj.CancelScheduledTasks()
        stateObj.Pending := false
        stateObj.TargetStartTicks := 0
        stateObj.IsRestarting := false
        if stateObj.Enabled {
            stateObj.TransitionTo(GuardPhase.Initializing)
            this.UpdateState(path, stateObj, this.Text("初始化..."),
                GuardStatusKind.Initializing)
        }
        this.Log(this.Text("主进程监控异常：{1}",
            path " | orphaned-pending"))
        return true
    }

    BeginSnapshotWait(path, stateObj, purpose) {
        expectedGeneration := stateObj.Generation
        if !this.IsSupervisorCurrent(path, stateObj, expectedGeneration)
            || !stateObj.Enabled {
            return false
        }
        stateObj.ClearSnapshotCoordination()
        requestTicks := this.Runtime.processSnapshots.RequestFresh()
        if !this.IsSupervisorCurrent(path, stateObj, expectedGeneration)
            || !stateObj.Enabled
            || !requestTicks {
            return false
        }
        deadlineTicks := this.Now() + this.SnapshotWaitTimeoutMs
        task := purpose == "Restart"
            ? this.ScheduleRestartFor(path, stateObj,
                this.SnapshotWaitTimeoutMs)
            : this.ScheduleVerificationFor(path, stateObj,
                this.SnapshotWaitTimeoutMs)
        if !(task is TargetScheduledTask)
            return false
        stateObj.BeginSnapshotWait(purpose, requestTicks, deadlineTicks)
        stateObj.TargetStartTicks := 0
        stateObj.UncertainObservationCount := Min(
            stateObj.UncertainObservationCount + 1, 2)
        this.UpdateState(path, stateObj,
            this.Text("⏳ 等待进程状态..."),
            GuardStatusKind.WaitingObservation)
        if stateObj.UncertainObservationCount == 1 {
            this.Log(this.Text("暂时无法核对现有进程，延迟启动以避免重复实例：{1}",
                path))
        }
        return true
    }

    HandleUncertainObservation(path, stateObj, observation) {
        if !this.IsSupervisorCurrent(path, stateObj, stateObj.Generation)
            return false
        stateObj.ClearSnapshotCoordination()
        stateObj.UncertainObservationCount := Min(
            stateObj.UncertainObservationCount + 1, 2)
        ; 恢复询问弹窗开启期间收到未知观测时，不能清掉挂起标记导致分裂状态，
        ; 立即请求一份新后台快照以便尽快确认外部重启证据。
        if stateObj.HasOwnProp("StopPromptPending")
            && stateObj.StopPromptPending {
            stateObj.Pending := true
            stateObj.TargetStartTicks := 0
            this.RequestFreshSnapshotIfSupported()
            this.LogUncertainObservation(path, observation)
            return false
        }
        stateObj.Pending := false
        stateObj.TargetStartTicks := 0
        this.UpdateState(path, stateObj,
            this.Text("⏳ 等待进程状态..."),
            GuardStatusKind.WaitingObservation)
        this.LogUncertainObservation(path, observation)
        return false
    }

    LogUncertainObservation(path, observation) {
        nowTicks := this.Now()
        diagnostic := this.BuildObservationDiagnostic(observation)
        diagnosticKey := path "|" diagnostic
        if (this.UncertainObservationLogKeys.Has(path)
            && this.UncertainObservationLogKeys[path] == diagnosticKey
            && this.UncertainObservationLogTicks.Has(path)
            && nowTicks - this.UncertainObservationLogTicks[path]
                < this.UncertainObservationLogRepeatMs) {
            return false
        }
        this.UncertainObservationLogKeys[path] := diagnosticKey
        this.UncertainObservationLogTicks[path] := nowTicks
        suffix := ""
        if diagnostic != ""
            suffix := this.Text("（{1}）", diagnostic)
        this.Log(this.Text(
            "暂时无法核对现有进程，延迟启动以避免重复实例：{1}{2}",
            path, suffix))
        return true
    }

    BuildObservationDiagnostic(observation) {
        source := ""
        reason := ""
        reasonCode := ""
        if IsObject(observation) {
            if observation.HasOwnProp("Source")
                source := observation.Source
            if observation.HasOwnProp("Reason")
                reason := observation.Reason
            if observation.HasOwnProp("ReasonCode")
                reasonCode := observation.ReasonCode
        }
        parts := []
        sourceText := this.DescribeObservationSource(source)
        if sourceText != ""
            parts.Push(this.Text("来源：{1}", sourceText))
        reasonText := ""
        if reason != ""
            reasonText := this.DiagnosticText(reason)
        else
            reasonText := this.DescribeObservationReason(reasonCode)
        if reasonText != ""
            parts.Push(this.Text("原因：{1}", reasonText))
        if reasonCode != ""
            parts.Push(this.Text("原因码：{1}", reasonCode))
        return this.JoinDiagnosticParts(parts)
    }

    DescribeObservationSource(source) {
        switch source {
            case "process-command":
                return this.Text("命令行探测")
            case "process-image", "process-image-native",
                "process-image-family":
                return this.Text("进程路径探测")
            case "process-working-directory":
                return this.Text("工作目录探测")
            case "process-snapshot":
                return this.Text("后台进程快照")
            case "process-name", "process-image-inferred":
                return this.Text("进程名探测")
            case "autohotkey-window":
                return this.Text("AutoHotkey 窗口探测")
            case "target-probe":
                return this.Text("目标探活配置")
        }
        if source != ""
            return this.DiagnosticText(source)
        return ""
    }

    DescribeObservationReason(reasonCode) {
        switch reasonCode {
            case ProcessObservationReason.SnapshotUnavailable:
                return this.Text("后台进程快照不可用")
            case ProcessObservationReason.CommandLineUnavailable:
                return this.Text("候选进程命令行不可用")
            case ProcessObservationReason.RelativeCommandTarget:
                return this.Text("命令行只提供相对目标路径，无法可靠匹配")
            case ProcessObservationReason.InaccessibleImagePath:
                return this.Text("候选进程镜像路径不可访问")
            case ProcessObservationReason.ProcessIdentityUnavailable:
                return this.Text("候选进程创建身份无法核对")
            case ProcessObservationReason.AmbiguousTarget:
                return this.Text("存在多个候选进程，无法唯一确认")
            case ProcessObservationReason.InvalidProbe:
                return this.Text("目标探活规格无效")
        }
        return ""
    }

    JoinDiagnosticParts(parts) {
        result := ""
        for _, part in parts {
            if part == ""
                continue
            if result != ""
                result .= "；"
            result .= part
        }
        return result
    }

    ScheduleRestartPreservingSnapshot(path, stateObj, delayMs) {
        snapshotIndex := stateObj.TakeSnapshotEvidence("Restart")
        wasWaiting := stateObj.IsSnapshotWaitCurrent("Restart")
        if wasWaiting {
            requestTicks := stateObj.SnapshotRequestTicks
            deadlineTicks := stateObj.SnapshotWaitDeadlineTicks
            notBeforeTicks := stateObj.SnapshotNotBeforeTicks
        }
        task := this.ScheduleRestartFor(path, stateObj, delayMs)
        if !(task is TargetScheduledTask)
            return ""
        if snapshotIndex is ProcessSnapshotIndex
            stateObj.StoreSnapshotEvidence("Restart", snapshotIndex)
        else if wasWaiting
            stateObj.BeginSnapshotWait("Restart", requestTicks,
                deadlineTicks, notBeforeTicks)
        if (snapshotIndex is ProcessSnapshotIndex || wasWaiting)
            stateObj.TargetStartTicks := 0
        return task
    }

    Restart(path, expectedSupervisor := "", scheduledTask := "") {
        if this.Stopped
            return
        path := this.NormalizePath(path)
        if !this.Runtime.guardWorkGate.TryEnter("GuardRestart") {
            if (scheduledTask is TargetScheduledTask
                && !this.IsScheduledTaskCurrent(path, expectedSupervisor,
                    scheduledTask, "Restart"))
                return
            if expectedSupervisor is TargetSupervisor
                this.ScheduleRestartPreservingSnapshot(path,
                    expectedSupervisor, 100)
            else
                this.ScheduleRestart(path, 100)
            return
        }
        try this.RestartCore(path, expectedSupervisor, scheduledTask)
        finally this.Runtime.guardWorkGate.Leave()
    }

    RestartCore(path, expectedSupervisor := "", scheduledTask := "") {
        path := this.NormalizePath(path)
        if scheduledTask is TargetScheduledTask {
            if !this.IsScheduledTaskCurrent(path, expectedSupervisor,
                scheduledTask, "Restart")
                return
            stateObj := expectedSupervisor
            if !stateObj.ConsumeScheduledTask(scheduledTask, "Restart")
                return
        } else {
            if !this.Runtime.appStates.Has(path)
                return
            stateObj := this.Runtime.appStates[path]
            stateObj.CancelScheduledTasks()
        }
        operationGeneration := stateObj.Generation
        if stateObj.IsRestarting {
            this.ScheduleRestartPreservingSnapshot(path, stateObj, 1000)
            return
        }
        snapshotIndex := stateObj.TakeSnapshotEvidence("Restart")
        if !(snapshotIndex is ProcessSnapshotIndex)
            && stateObj.IsSnapshotWaitCurrent("Restart") {
            if this.Now() < stateObj.SnapshotWaitDeadlineTicks {
                remainingMs := Max(1, stateObj.SnapshotWaitDeadlineTicks
                    - this.Now())
                requestTicks := stateObj.SnapshotRequestTicks
                deadlineTicks := stateObj.SnapshotWaitDeadlineTicks
                notBeforeTicks := stateObj.SnapshotNotBeforeTicks
                retryTask := this.ScheduleRestartFor(path, stateObj,
                    remainingMs)
                if retryTask is TargetScheduledTask {
                    stateObj.BeginSnapshotWait("Restart", requestTicks,
                        deadlineTicks, notBeforeTicks)
                    stateObj.TargetStartTicks := 0
                }
                return
            }
            stateObj.ClearSnapshotCoordination()
            this.HandleUncertainObservation(path, stateObj,
                ProcessObservation.Unknown(this.Now(), "process-command",
                    "等待后台进程快照超时",
                    ProcessObservationReason.SnapshotUnavailable))
            return
        }
        if !stateObj.Enabled {
            stateObj.Pending := false
            stateObj.TargetStartTicks := 0
            return
        }

        if InStr(path, "\") {
            SplitPath(path, , , &restartExtension)
            if (StrLower(restartExtension) == "lnk"
                && this.InvokeRefreshShortcutIdentity(path, stateObj, true)) {
                if this.Callbacks.HasOwnProp("SaveApps")
                    this.Callbacks.SaveApps.Call()
            }
            existingObservation := this.Callbacks.ObserveTarget.Call(path,
                snapshotIndex, snapshotIndex is ProcessSnapshotIndex
                    ? 0 : 1000)
            if !this.IsSupervisorCurrent(path, stateObj,
                operationGeneration)
                return
            if existingObservation.IsRunning() {
                this.ApplyRunningObservationIdentity(path, stateObj,
                    existingObservation)
                this.Log(this.Text("进程仍在运行，忽略重复启动：{1}", path))
                stateObj.Pending := false
                stateObj.TargetStartTicks := 0
                this.Callbacks.UpdateRunningState.Call(path, stateObj,
                    operationGeneration)
                return
            }
            if existingObservation.IsUnknown() {
                if existingObservation.NeedsFreshSnapshot()
                    && !(snapshotIndex is ProcessSnapshotIndex) {
                    if this.BeginSnapshotWait(path, stateObj, "Restart")
                        return
                    if !this.CanOperationContinue(path, stateObj,
                        operationGeneration)
                        return
                }
                this.HandleUncertainObservation(path, stateObj,
                    existingObservation)
                return
            }
            stateObj.UncertainObservationCount := 0
            this.Callbacks.ClearProcessIdentity.Call(stateObj)
        } else if this.Callbacks.StateProcessIdentityIsValid.Call(path,
            stateObj) {
            this.Log(this.Text("进程仍在运行，忽略重复启动：{1}", path))
            stateObj.Pending := false
            stateObj.TargetStartTicks := 0
            this.Callbacks.UpdateRunningState.Call(path, stateObj,
                operationGeneration)
            return
        }
        targetPlan := this.Callbacks.GetTargetSpecs.Call(path, stateObj,
            true)
        launchPlan := targetPlan.Launch
        if !launchPlan.Available {
            stateObj.Pending := false
            stateObj.TargetStartTicks := 0
            this.UpdateState(path, stateObj, this.Text("❌ 程序不存在"),
                GuardStatusKind.ProgramMissing)
            this.Log(this.Text("启动前没有可用的启动目标，已停止重试：{1}{2}", path,
                launchPlan.UnavailableReason != ""
                    ? this.Text("（{1}）",
                        this.DiagnosticText(
                            launchPlan.UnavailableReason)) : ""))
            return
        }
        if !this.CanOperationContinue(path, stateObj,
            operationGeneration)
            return
        stateObj.IsRestarting := true
        stateObj.TransitionTo(GuardPhase.Starting)
        stateObj.TargetStartTicks := 0
        stateObj.VerifyAttempts := 0
        this.UpdateState(path, stateObj, this.Text("🚀 正在启动..."),
            GuardStatusKind.Starting)
        SplitPath(path, &targetName)
        maxAttempts := this.Runtime.retryDelayArray.Length

        try {
            if !this.CanOperationContinue(path, stateObj,
                operationGeneration)
                return
            if stateObj.StoppedEvidenceCreationTime == ""
                stateObj.StoppedEvidenceCreationTime :=
                    this.BuildStoppedBaselineTime(this.Now(), this.Now())
            outputLogPath := launchPlan.Kind == TargetLaunchKind.Batch
                ? this.Callbacks.GetLogFilePath.Call(path) : ""
            launchResult := this.Runtime.targetLauncher.Launch(launchPlan,
                A_AhkPath, A_IsCompiled, outputLogPath)
            newPid := launchResult.PID
            isAdmin := launchPlan.RunAsAdmin
            if outputLogPath != ""
                this.Log(this.Text("已启动批处理并重定向输出到：{1}",
                    outputLogPath))

            if !this.CanOperationContinue(path, stateObj,
                operationGeneration) {
                stateObj.Pending := false
                stateObj.TargetStartTicks := 0
                return
            }

            if targetPlan.IsOneShot {
                this.Callbacks.ClearProcessIdentity.Call(stateObj, false)
                stateObj.Pending := false
                stateObj.FailCount := 0
                stateObj.TransitionTo(GuardPhase.Running)
                this.UpdateState(path, stateObj,
                    this.Text("✅ 已启动（非驻留目标）"),
                    GuardStatusKind.Running)
                this.Log(this.Text("已启动非驻留目标：{1}",
                    targetName ? targetName : path))
                return
            }

            ; Run 返回的 PID 可能属于启动器、文件关联宿主或 UAC 中间进程。
            ; 它只用于诊断，绝不在目标探测确认前写入受信进程身份。
            verificationNeedsCommandLine := targetPlan.Probe.Kind
                == TargetProbeKind.CommandTarget
            verificationRequestTicks := verificationNeedsCommandLine
                ? this.Runtime.processSnapshots.RequestFresh() : 0
            this.Log(this.Text("已发送启动指令：{1}{2}",
                targetName ? targetName : path,
                isAdmin ? this.Text("（管理员权限）") : ""))
            this.UpdateState(path, stateObj,
                this.Text("⏳ 验证运行状态..."),
                GuardStatusKind.Verifying)
            verificationDelayMs := this.LaunchVerificationDelayMs
            verificationDueTicks := this.Now() + verificationDelayMs
            verificationTask := this.ScheduleVerificationFor(path, stateObj,
                verificationDelayMs)
            if verificationRequestTicks
                && verificationTask is TargetScheduledTask {
                stateObj.BeginSnapshotWait("Verify", verificationRequestTicks,
                    this.Now() + this.SnapshotWaitTimeoutMs,
                    verificationDueTicks)
            }
        } catch as restartError {
            this.ProcessRestartFailure(path, targetName, maxAttempts,
                restartError.Message, stateObj, operationGeneration)
        } finally {
            stateObj.IsRestarting := false
        }
    }

    ProcessRestartFailure(path, targetName, maxAttempts, errorMessage,
        expectedSupervisor, expectedGeneration) {
        if !this.IsSupervisorCurrent(path, expectedSupervisor,
            expectedGeneration)
            return
        stateObj := expectedSupervisor
        stateObj.FailCount := Min(stateObj.FailCount + 1, maxAttempts)
        this.Log(this.Text("启动失败 [{1}/{2}]：{3} - {4}",
            stateObj.FailCount, maxAttempts, targetName ? targetName : path,
            this.DiagnosticText(errorMessage)))

        retryAction := RestartPolicy.NextAfterFailure(stateObj.FailCount,
            this.Runtime.retryDelayArray)
        if !retryAction.CoolingDown {
            this.ScheduleRestartFor(path, stateObj, retryAction.DelayMs)
            this.Log(this.Text("等待 {1} 秒后进行第 {2} 次尝试...",
                retryAction.DelayMs / 1000, retryAction.Attempt))
        } else {
            this.ScheduleRestartFor(path, stateObj, retryAction.DelayMs,
                GuardPhase.CoolingDown)
            this.UpdateState(path, stateObj,
                this.Text("⏳ 启动失败，稍后自动重试"),
                GuardStatusKind.LaunchRetry)
            this.Log(this.Text("已用完快速重试，将每隔 {1} 秒继续尝试启动：{2}",
                retryAction.DelayMs / 1000, targetName))
        }
    }

    Verify(path, expectedSupervisor := "", scheduledTask := "") {
        if this.Stopped
            return
        path := this.NormalizePath(path)
        if !this.Runtime.guardWorkGate.TryEnter("GuardVerify") {
            if (scheduledTask is TargetScheduledTask
                && !this.IsScheduledTaskCurrent(path, expectedSupervisor,
                    scheduledTask, "Verify"))
                return
            this.ScheduleVerificationFor(path, expectedSupervisor, 100)
            return
        }
        try this.VerifyCore(path, expectedSupervisor, scheduledTask)
        finally this.Runtime.guardWorkGate.Leave()
    }

    VerifyCore(path, expectedSupervisor := "", scheduledTask := "") {
        path := this.NormalizePath(path)
        if scheduledTask is TargetScheduledTask {
            if !this.IsScheduledTaskCurrent(path, expectedSupervisor,
                scheduledTask, "Verify")
                return
            stateObj := expectedSupervisor
            if !stateObj.ConsumeScheduledTask(scheduledTask, "Verify")
                return
        } else {
            if !this.Runtime.appStates.Has(path)
                return
            stateObj := this.Runtime.appStates[path]
        }
        operationGeneration := stateObj.Generation
        snapshotIndex := stateObj.TakeSnapshotEvidence("Verify")
        if !stateObj.Enabled
            return
        hasLiveIdentity := this.Callbacks.StateProcessIdentityIsValid.Call(
            path, stateObj)
        if hasLiveIdentity
            stateObj.ClearSnapshotCoordination()
        else if !(snapshotIndex is ProcessSnapshotIndex)
            && stateObj.IsSnapshotWaitCurrent("Verify") {
            if this.Now() < stateObj.SnapshotWaitDeadlineTicks {
                remainingMs := Max(1, stateObj.SnapshotWaitDeadlineTicks
                    - this.Now())
                this.ScheduleVerificationFor(path, stateObj, remainingMs)
                stateObj.TargetStartTicks := 0
                return
            }
            stateObj.ClearSnapshotCoordination()
            this.HandleUncertainObservation(path, stateObj,
                ProcessObservation.Unknown(this.Now(), "process-command",
                    "等待后台进程快照超时",
                    ProcessObservationReason.SnapshotUnavailable))
            return
        }

        SplitPath(path, &targetName)
        verificationObservation := hasLiveIdentity
            ? ProcessObservation.Running(stateObj.PID,
                stateObj.PIDCreationIdentity, this.Now(), "cached-identity")
            : this.Callbacks.ObserveTarget.Call(path, snapshotIndex)
        if !this.IsSupervisorCurrent(path, stateObj, operationGeneration)
            return
        if verificationObservation.IsRunning() {
            stateObj.ClearSnapshotCoordination()
            stateObj.UncertainObservationCount := 0
            this.ApplyRunningObservationIdentity(path, stateObj,
                verificationObservation)
            this.Callbacks.UpdateRunningState.Call(path, stateObj,
                operationGeneration)
            stateObj.FailCount := 0
            stateObj.VerifyAttempts := 0
            stateObj.Pending := false
            this.Log(this.Text("启动成功且运行稳定：{1}",
                targetName ? targetName : path))
        } else if verificationObservation.IsUnknown() {
            if verificationObservation.NeedsFreshSnapshot()
                && !(snapshotIndex is ProcessSnapshotIndex) {
                if this.BeginSnapshotWait(path, stateObj, "Verify")
                    return
                if !this.CanOperationContinue(path, stateObj,
                    operationGeneration)
                    return
            }
            this.HandleUncertainObservation(path, stateObj,
                verificationObservation)
        } else {
            stateObj.ClearSnapshotCoordination()
            stateObj.UncertainObservationCount := 0
            stateObj.VerifyAttempts++
            if stateObj.VerifyAttempts < this.LaunchStoppedEvidenceRequired {
                retryDelayMs := this.LaunchVerificationRetryDelayMs
                retryDueTicks := this.Now() + retryDelayMs
                retryTask := this.ScheduleVerificationFor(path, stateObj,
                    retryDelayMs)
                if retryTask is TargetScheduledTask {
                    ; 命令型与工作目录型目标依赖完整进程快照。只有首次复核确有需要
                    ; 时才请求一次新快照；原生 EXE 继续使用轻量的即时系统快照。
                    targetPlan := this.Callbacks.GetTargetSpecs.Call(path,
                        stateObj, false)
                    probeKind := targetPlan.Probe.Kind
                    if (probeKind == TargetProbeKind.CommandTarget
                        || probeKind == TargetProbeKind.WorkingDirectory) {
                        requestTicks := this.Runtime.processSnapshots
                            .RequestFresh()
                        if requestTicks {
                            stateObj.BeginSnapshotWait("Verify", requestTicks,
                                this.Now() + this.SnapshotWaitTimeoutMs,
                                retryDueTicks)
                        }
                    }
                    stateObj.Pending := true
                    stateObj.TargetStartTicks := 0
                    this.UpdateState(path, stateObj,
                        this.Text("⏳ 验证运行状态..."),
                        GuardStatusKind.Verifying)
                    return
                }
            }
            this.ProcessRestartFailure(path, targetName,
                this.Runtime.retryDelayArray.Length,
                this.Text("进程启动后迅速退出或未成功常驻后台"), stateObj,
                operationGeneration)
        }
    }

    NormalizePath(path) {
        return this.Callbacks.NormalizeTargetPath.Call(path)
    }

    UpdateState(path, expectedSupervisor, statusText, statusKind := "") {
        expectedGeneration := expectedSupervisor is TargetSupervisor
            ? expectedSupervisor.Generation : 0
        if !this.IsSupervisorCurrent(path, expectedSupervisor,
            expectedGeneration) || !expectedSupervisor.Enabled
            return false
        this.Callbacks.UpdateState.Call(path, statusText,
            expectedSupervisor, expectedGeneration, false, statusKind)
        return true
    }

    Log(message) {
        this.Callbacks.Log.Call(message)
    }

    Text(template, values*) {
        if this.Callbacks.HasOwnProp("Localize")
            && IsObject(this.Callbacks.Localize) {
            return this.Callbacks.Localize.Call(template, values*)
        }
        return values.Length ? Format(template, values*) : template
    }

    DiagnosticText(value) {
        if this.Callbacks.HasOwnProp("LocalizeDiagnostic")
            && IsObject(this.Callbacks.LocalizeDiagnostic) {
            return this.Callbacks.LocalizeDiagnostic.Call(value)
        }
        return this.Text(value)
    }

    LogTargetMonitorError(path, targetError) {
        nowTicks := this.Now()
        if (this.TargetErrorLogTicks.Has(path)
            && nowTicks - this.TargetErrorLogTicks[path] < 30000) {
            return false
        }
        this.TargetErrorLogTicks[path] := nowTicks
        errorMessage := IsObject(targetError)
            && targetError.HasOwnProp("Message")
            ? targetError.Message : String(targetError)
        if IsObject(targetError) {
            if targetError.HasOwnProp("File") && targetError.File != ""
                errorMessage .= " | " targetError.File
            if targetError.HasOwnProp("Line") && targetError.Line
                errorMessage .= ":" targetError.Line
            if targetError.HasOwnProp("What") && targetError.What != ""
                errorMessage .= " | " targetError.What
        }
        this.Log(this.Text("主进程监控异常：{1}",
            path " | " this.DiagnosticText(errorMessage)))
        return true
    }

    Now() {
        if this.Runtime.scheduler is WatchdogScheduler
            return this.Runtime.scheduler.Now()
        return DllCall("kernel32\GetTickCount64", "UInt64")
    }
}
