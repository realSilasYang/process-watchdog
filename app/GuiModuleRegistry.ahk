; 短生命周期窗口注册表与应用关闭协调器。
; 各对话框由注册表实例持有，窗口销毁后由自身清空控件引用；关闭流程则按
; “停止守护任务、关闭界面、释放绘图与图标资源”的顺序收敛，保证重复调用仍安全。

class GuiModuleRegistry {
    __New(mainGui) {
        this.mainGui := mainGui
        this.display := CustomDisplayDialog(mainGui)
        this.environment := EnvironmentSettingsDialog(mainGui)
        this.log := LogWindow(mainGui)
        this.batchOutputLogNotice := BatchOutputLogNoticeWindow(mainGui)
        this.settings := SettingsWindow(mainGui)
        this.about := AboutWindow(mainGui)
        this.help := HelpWindow(mainGui)
        this.supportInfo := SupportInfoWindow(mainGui)
        this.donation := DonationWindow(mainGui)
        this.addItem := AddItemDialog(mainGui)
        this.tooltip := DarkTooltipWindow()
        this.historyToast := HistoryToastWindow()
        this.targetRelocation := TargetRelocationPrompt(mainGui)
        this.prewarmed := false
        this.stopped := false
        if App.HasOwnProp("targetRelocationService")
            SetTimer(ObjBindMethod(App.targetRelocationService,
                "RedeliverPending"), -1)
        if !IsHeadlessWorkerLaunch() && IsSet(Main) && IsObject(Main)
                && Main.HasOwnProp("lv") && IsObject(Main.lv)
            this.EnsurePrewarmed()
    }

    EnsurePrewarmed() {
        ; 启动末尾及显示设置热切换后预先完成字体、矢量图标、动态库与全部二级窗口装配，换取交互零等待。
        if this.stopped || this.prewarmed || IsHeadlessWorkerLaunch()
            return false
        if !IsObject(this.mainGui) || !(this.mainGui is Gui)
            return false
        this.prewarmed := true
        try LocalizationService.Prewarm()
        try WatchdogTaskStatusCache.EnsureLoaded()
        try PrewarmButtonLucideIcons(this.mainGui.Hwnd)
        try EnsureIconResampler()
        for module in [this.tooltip, this.historyToast, this.settings,
                this.addItem, this.supportInfo, this.help, this.about,
                this.donation, this.display, this.environment, this.log,
                this.batchOutputLogNotice] {
            if this.stopped
                break
            try module.Prewarm()
        }
        return true
    }

    HideTransientWindows() {
        this.tooltip.Hide()
        this.historyToast.Hide()
        this.addItem.HideTransientWindows()
    }

    Shutdown(*) {
        if this.stopped
            return
        this.stopped := true
        ; 先关闭可能拥有后台工作器的窗口，再销毁全部热驻留二级窗口与提示窗资源。
        try this.addItem.Shutdown()
        try this.log.Shutdown()
        try this.batchOutputLogNotice.Shutdown()
        try this.settings.Shutdown()
        try this.donation.Shutdown()
        try this.about.Shutdown()
        try this.help.Shutdown()
        try this.supportInfo.Shutdown()
        try this.display.Shutdown()
        try this.environment.Shutdown()
        try this.tooltip.Shutdown()
        try this.historyToast.Shutdown()
        try this.targetRelocation.Shutdown()
    }
}

ShutdownApplication(*) {
    if IsSet(App) {
        if App.shutdownStarted
            return
        App.shutdownStarted := true
        App.reloadInProgress := true
    }

    try {
        if IsSet(App) {
            App.guardMutationQueue.Shutdown()
            App.guardRuntime.Shutdown()
            App.processSnapshots.Stop()
        }
    } catch as shutdownError {
        ReportShutdownFailure(Tr("核心守护"), shutdownError)
    }
    try ShutdownApplicationUi()
    catch as shutdownError
        ReportShutdownFailure(Tr("界面资源"), shutdownError)
    try ShutdownRoundedButtonRenderer()
    catch as shutdownError
        ReportShutdownFailure(Tr("按钮绘制器"), shutdownError)
    try ShutdownIconResampler()
    catch as shutdownError
        ReportShutdownFailure(Tr("图标缩放器"), shutdownError)
    try ShutdownApplicationResources()
    catch as shutdownError
        ReportShutdownFailure(Tr("应用资源"), shutdownError)

    if IsSet(App)
        App.shutdownCompleted := true
}

ExitApplication(exitCode := 0) {
    ; 工作模式在主界面创建前就会退出。先显式完成一次清理，使 OnExit
    ; 只执行幂等空操作，避免清理异常中断 ExitApp 后继续进入正常启动。
    ShutdownApplication()
    ExitApp(exitCode)
}

ReportShutdownFailure(stageName, shutdownError) {
    details := FormatRuntimeErrorDetails(shutdownError)
    message := Tr("退出清理异常（{1}）：{2}", stageName, details)
    try LogMsg(message)
    try FileAppend(FormatTime(, "yyyy-MM-dd HH:mm:ss") " " message "`r`n",
        A_Temp "\ProcessWatchdogShutdownErrors.log", "UTF-8")
}

FormatRuntimeErrorDetails(runtimeError) {
    if !IsObject(runtimeError)
        return String(runtimeError)
    details := TrDiagnostic(runtimeError.Message)
    try {
        if runtimeError.File != "" {
            details .= "`n" runtimeError.File
            if runtimeError.Line
                details .= Tr("（第 {1} 行）", runtimeError.Line)
        }
    }
    try {
        if runtimeError.What != ""
            details .= Tr("`n位置：{1}", runtimeError.What)
    }
    return details
}

ShutdownApplicationUi(*) {
    try SetTimer(UpdateCountdownUI, 0)
    try ShutdownMainListSmoothScroll()
    try ShutdownContextMenuPresenter()
    if IsSet(App) {
        dpiRebuildTimer := App.iconResources.CancelDpiRebuild()
        if dpiRebuildTimer
            try SetTimer(dpiRebuildTimer, 0)
    }
    if IsSet(GuiModules)
        try GuiModules.Shutdown()
    if IsSet(App)
        try App.fileScanner.Shutdown()
    if !IsSet(Main)
        return
    if Main.contextPopup
        try Main.contextPopup.Dispose()
    if Main.listSelectionPresenter
        try Main.listSelectionPresenter.Dispose()
    try UnregisterGuiControls(Main.gui.Hwnd)
    try ReleaseWindowIcons(Main.gui.Hwnd)
    if Main.appIcons {
        mainImageList := Main.appIcons
        Main.appIcons := 0
        try Main.lv.SetImageList(0, 1)
        try Main.lv.IL := 0
        RetireMainImageList(mainImageList)
    }
    if IsSet(App)
        App.iconResources.ClearCache()
}

AcquireApplicationMutex(&alreadyExists := false) {
    mutexHandle := DllCall("kernel32\CreateMutexW", "Ptr", 0, "Int", false,
        "WStr", "Global\Watchdog_Mutex_Strict", "Ptr")
    lastError := DllCall("kernel32\GetLastError", "UInt")
    alreadyExists := mutexHandle && lastError == 183 ; ERROR_ALREADY_EXISTS：同名单实例锁已经存在。
    return mutexHandle
}

GetReloadHandoffPid() {
    for argumentIndex, argument in A_Args {
        if StrLower(argument) != "--reload-handoff"
            || argumentIndex >= A_Args.Length
            continue
        try handoffPid := Integer(A_Args[argumentIndex + 1])
        catch
            return 0
        currentPid := DllCall("kernel32\GetCurrentProcessId", "UInt")
        return handoffPid > 0 && handoffPid != currentPid ? handoffPid : 0
    }
    return 0
}

ReleaseApplicationMutex() {
    if !App.mutexHandle
        return
    try DllCall("kernel32\CloseHandle", "Ptr", App.mutexHandle)
    App.mutexHandle := 0
}

ShutdownApplicationResources(*) {
    if IsSet(App) && App.HasOwnProp("manualStopReconcileTimer")
        try SetTimer(App.manualStopReconcileTimer, 0)
    if App.appsDirty
        try SaveAppsToIni(false)
    try SetTimer(App.configSaveRetryTimer, 0)
    try App.processSnapshots.Stop()
    try App.ClearPendingProcessSnapshot()
    try App.applicationUpdateService.Shutdown()
    try App.svgRenderer.Shutdown()
    ReleaseApplicationMutex()
    try ReleaseWindowIcons(A_ScriptHwnd)
    try ReleaseCachedApplicationIcons()
}

OnManagedWindowSystemCommand(wParam, lParam, msg, hwnd) {
    command := wParam & 0xFFF0
    if (command == Win32.SC_MINIMIZE) {
        ; 独立最小化会先隐藏窗口以重建任务栏按钮，DWM 因此丢失最后一帧，
        ; 任务栏缩略图和预览只剩白色占位。隐藏前截取窗口画面作为图标化预览。
        captured := WindowHierarchy.FindOwnerHwnd(hwnd)
            && IconicWindowPreview.Capture(hwnd)
        if WindowHierarchy.MinimizeChildIndependently(hwnd)
            return 0
        if captured
            IconicWindowPreview.Release(hwnd)
    }
    if (command == Win32.SC_RESTORE || command == Win32.SC_MAXIMIZE) {
        IconicWindowPreview.Release(hwnd)
        WindowHierarchy.PrepareChildRestore(hwnd)
    }
}

; 已最小化下级窗口的任务栏缩略图与悬停预览。
; 预览位图在最小化前由 PrintWindow 截取，窗口恢复、关闭或已不再处于最小化
; 状态时立即释放并关闭图标化表示，让 DWM 恢复实时缩略图。
class IconicWindowPreview {
    static Entries := Map()
    static MessagesRegistered := false

    static Capture(hwnd) {
        this.Prune()
        this.Release(hwnd)
        if !hwnd || !DllCall("user32\IsWindowVisible", "Ptr", hwnd, "Int")
            || DllCall("user32\IsIconic", "Ptr", hwnd, "Int")
            return false
        if !RoundedButtonRenderer.EnsureStarted()
            return false
        rect := Buffer(16, 0)
        if !DllCall("user32\GetWindowRect", "Ptr", hwnd, "Ptr", rect, "Int")
            return false
        width := NumGet(rect, 8, "Int") - NumGet(rect, 0, "Int")
        height := NumGet(rect, 12, "Int") - NumGet(rect, 4, "Int")
        if width <= 0 || height <= 0
            return false
        bitmap := 0
        screenDc := DllCall("user32\GetDC", "Ptr", 0, "Ptr")
        memDc := screenDc
            ? DllCall("gdi32\CreateCompatibleDC", "Ptr", screenDc, "Ptr") : 0
        dib := 0
        try {
            if !memDc
                return false
            info := Buffer(40, 0)
            NumPut("UInt", 40, info, 0)
            NumPut("Int", width, info, 4)
            NumPut("Int", -height, info, 8)
            NumPut("UShort", 1, info, 12)
            NumPut("UShort", 32, info, 14)
            bits := 0
            dib := DllCall("gdi32\CreateDIBSection", "Ptr", memDc, "Ptr", info,
                "UInt", 0, "Ptr*", &bits, "Ptr", 0, "UInt", 0, "Ptr")
            if !dib
                return false
            previous := DllCall("gdi32\SelectObject", "Ptr", memDc,
                "Ptr", dib, "Ptr")
            ; 完整内容模式同时截取 DWM 绘制的深色标题栏与窗口正文。
            printed := DllCall("user32\PrintWindow", "Ptr", hwnd,
                "Ptr", memDc, "UInt", 2, "Int")
            DllCall("gdi32\SelectObject", "Ptr", memDc, "Ptr", previous, "Ptr")
            if !printed
                return false
            ; GDI 截图的 Alpha 通道为 0；按 32 位 RGB 读入后整体视为不透明。
            if DllCall("gdiplus\GdipCreateBitmapFromHBITMAP", "Ptr", dib,
                "Ptr", 0, "Ptr*", &bitmap, "Int") || !bitmap {
                bitmap := 0
                return false
            }
        } finally {
            if dib
                DllCall("gdi32\DeleteObject", "Ptr", dib)
            if memDc
                DllCall("gdi32\DeleteDC", "Ptr", memDc)
            if screenDc
                DllCall("user32\ReleaseDC", "Ptr", 0, "Ptr", screenDc)
        }
        this.Entries[hwnd] := {Bitmap: bitmap, Width: width, Height: height}
        this.EnsureMessages()
        this.SetIconicRepresentation(hwnd, true)
        DllCall("dwmapi\DwmInvalidateIconicBitmaps", "Ptr", hwnd, "Int")
        return true
    }

    static Release(hwnd) {
        if !hwnd || !this.Entries.Has(hwnd)
            return false
        entry := this.Entries.Delete(hwnd)
        try DllCall("gdiplus\GdipDisposeImage", "Ptr", entry.Bitmap)
        if DllCall("user32\IsWindow", "Ptr", hwnd, "Int")
            this.SetIconicRepresentation(hwnd, false)
        return true
    }

    static Prune() {
        staleWindows := []
        for hwnd in this.Entries {
            if !DllCall("user32\IsWindow", "Ptr", hwnd, "Int")
                staleWindows.Push(hwnd)
        }
        for hwnd in staleWindows
            this.Release(hwnd)
    }

    static SetIconicRepresentation(hwnd, enabled) {
        value := enabled ? 1 : 0
        ; 10：窗口自行提供图标化位图；7：强制 DWM 使用图标化表示。
        DllCall("dwmapi\DwmSetWindowAttribute", "Ptr", hwnd, "UInt", 10,
            "Int*", value, "UInt", 4, "Int")
        DllCall("dwmapi\DwmSetWindowAttribute", "Ptr", hwnd, "UInt", 7,
            "Int*", value, "UInt", 4, "Int")
    }

    static EnsureMessages() {
        if this.MessagesRegistered
            return
        OnMessage(0x0323, ObjBindMethod(this, "OnThumbnailRequest"))
        OnMessage(0x0326, ObjBindMethod(this, "OnLivePreviewRequest"))
        this.MessagesRegistered := true
    }

    static GetIconicEntry(hwnd) {
        if !this.Entries.Has(hwnd)
            return ""
        ; 通过其他途径恢复的窗口不应继续显示过期截图。
        if !DllCall("user32\IsIconic", "Ptr", hwnd, "Int") {
            this.Release(hwnd)
            return ""
        }
        return this.Entries[hwnd]
    }

    static OnThumbnailRequest(wParam, lParam, msg, hwnd) {
        entry := this.GetIconicEntry(hwnd)
        if !IsObject(entry)
            return
        maxWidth := (lParam >> 16) & 0xFFFF
        maxHeight := lParam & 0xFFFF
        if maxWidth <= 0 || maxHeight <= 0
            return 0
        scale := Min(maxWidth / entry.Width, maxHeight / entry.Height, 1)
        hbitmap := this.CreateScaledHBitmap(entry.Bitmap,
            Max(1, Floor(entry.Width * scale)),
            Max(1, Floor(entry.Height * scale)))
        if hbitmap {
            DllCall("dwmapi\DwmSetIconicThumbnail", "Ptr", hwnd,
                "Ptr", hbitmap, "UInt", 0, "Int")
            DllCall("gdi32\DeleteObject", "Ptr", hbitmap)
        }
        return 0
    }

    static OnLivePreviewRequest(wParam, lParam, msg, hwnd) {
        entry := this.GetIconicEntry(hwnd)
        if !IsObject(entry)
            return
        hbitmap := 0
        if !DllCall("gdiplus\GdipCreateHBITMAPFromBitmap", "Ptr", entry.Bitmap,
            "Ptr*", &hbitmap, "UInt", 0xFF000000, "Int") && hbitmap {
            DllCall("dwmapi\DwmSetIconicLivePreviewBitmap", "Ptr", hwnd,
                "Ptr", hbitmap, "Ptr", 0, "UInt", 0, "Int")
            DllCall("gdi32\DeleteObject", "Ptr", hbitmap)
        }
        return 0
    }

    static CreateScaledHBitmap(source, width, height) {
        scaled := 0
        graphics := 0
        try {
            ; 32 位预乘 ARGB 画布，供 DWM 按完整不透明缩略图显示。
            if DllCall("gdiplus\GdipCreateBitmapFromScan0", "Int", width,
                "Int", height, "Int", 0, "Int", 0x26200A, "Ptr", 0,
                "Ptr*", &scaled, "Int") || !scaled
                return 0
            if DllCall("gdiplus\GdipGetImageGraphicsContext", "Ptr", scaled,
                "Ptr*", &graphics, "Int") || !graphics
                return 0
            DllCall("gdiplus\GdipSetInterpolationMode", "Ptr", graphics,
                "Int", 7)
            DllCall("gdiplus\GdipSetPixelOffsetMode", "Ptr", graphics,
                "Int", 2)
            if DllCall("gdiplus\GdipDrawImageRectI", "Ptr", graphics,
                "Ptr", source, "Int", 0, "Int", 0, "Int", width,
                "Int", height, "Int")
                return 0
            DllCall("gdiplus\GdipDeleteGraphics", "Ptr", graphics)
            graphics := 0
            hbitmap := 0
            if DllCall("gdiplus\GdipCreateHBITMAPFromBitmap", "Ptr", scaled,
                "Ptr*", &hbitmap, "UInt", 0xFF000000, "Int")
                return 0
            return hbitmap
        } finally {
            if graphics
                DllCall("gdiplus\GdipDeleteGraphics", "Ptr", graphics)
            if scaled
                DllCall("gdiplus\GdipDisposeImage", "Ptr", scaled)
        }
    }
}
