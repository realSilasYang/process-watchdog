; 原生主题适配与主窗口图标渲染管线。
; 图标获取按目标类型选择 Shell、图片解码或 SVG 渲染路径，并把缩放、透明通道、
; 图像列表所有权和 DPI 重建放在同一资源边界内，任何失败都必须回退并释放临时句柄。

/*  * ========================================================================
 * 5. 系统底层原生 UI 接口调用集
 * 通过 DWM 和 UxTheme 等组件，调整界面的明暗主题及原生组件适配。
 * ========================================================================
 */
ApplyNativeWindowTheme(hWnd) {
    ; 修改 DWM 窗口属性并许可窗口采用当前主题。进程级首选模式只由
    ; UiThemeService.Configure 设置，不能在每次创建窗口时用固定值覆盖。
    if !hWnd || !DllCall("user32\IsWindow", "Ptr", hWnd, "Int")
        return false
    dark := UiThemeService.IsDark()
    if (VerCompare(A_OSVersion, "10.0.17763") >= 0) {
        attr := VerCompare(A_OSVersion, "10.0.18985") >= 0 ? 20 : 19
        try DllCall("dwmapi\DwmSetWindowAttribute", "Ptr", hWnd,
            "Int", attr, "Int*", dark ? 1 : 0, "Int", 4)
        UiThemeService.AllowDarkModeForWindow(hWnd, dark)
    }
    return true
}

; 所有生产子窗口统一经过此入口映射到屏幕。自动化测试可以保留真实窗口、
; 控件和布局生命周期，同时禁止批量窗口闪现在用户桌面；正常运行不改变 Show
; 的任何选项或时序。
class ApplicationWindowPresenter {
    static AutomationHidden := false
    static PresentingHwnd := 0

    static SetAutomationHidden(hidden) {
        this.AutomationHidden := !!hidden
    }

    static Show(guiObj, options := "", beforeReveal := "") {
        if !IsObject(guiObj)
            return false
        showOptions := UiScaleService.ScaleShowOptions(options)
        hasHide := RegExMatch(showOptions, "i)(^|\s)Hide(?:\s|$)") != 0
        if this.AutomationHidden && !hasHide {
            showOptions := Trim("Hide " showOptions)
            hasHide := true
        }
        if hasHide {
            guiObj.Show(showOptions)
            UiScaleService.ApplyWindow(guiObj)
            if IsObject(beforeReveal)
                beforeReveal.Call()
            return true
        }
        hwnd := guiObj.Hwnd
        hasNoActivate := RegExMatch(showOptions,
            "i)(^|\s)NoActivate(?:\s|$)") != 0
        hasAutoSize := RegExMatch(showOptions,
            "i)(^|\s)AutoSize(?:\s|$)") != 0
        noActivateOptions := hasNoActivate
            ? showOptions : Trim("NoActivate " showOptions)
        ; 先在 DWM 遮蔽态以 NoActivate 映射并批量完成缩放与重绘，再单帧揭示并直接激活，
        ; 避免 Gui.Show 内部的焦点重试等待以及未缩放控件先行露出的二次跳变。
        cloakApplied := FirstVisibleWindowPresenter.SetCloaked(hwnd, true)
        try {
            guiObj.Show(noActivateOptions)
            UiScaleService.ApplyWindow(guiObj)
            if hasAutoSize
                guiObj.Show(noActivateOptions)
            if IsObject(beforeReveal)
                beforeReveal.Call()
            DllCall("user32\RedrawWindow", "Ptr", hwnd, "Ptr", 0,
                "Ptr", 0, "UInt", Win32.RDW_LAYOUT_REFRESH, "Int")
        } finally {
            if cloakApplied
                FirstVisibleWindowPresenter.SetCloaked(hwnd, false)
        }
        if !hasNoActivate {
            this.PresentingHwnd := hwnd
            try this.ActivateWindowFast(hwnd)
            finally this.PresentingHwnd := 0
        }
        expectedHwnd := hwnd
        SetTimer(ObjBindMethod(this, "RefreshPresentedWindow",
            guiObj, expectedHwnd), -1)
        return true
    }

    static ActivateWindowFast(hwnd) {
        if !hwnd || !DllCall("user32\IsWindow", "Ptr", hwnd, "Int")
            return false
        DllCall("user32\SetActiveWindow", "Ptr", hwnd, "Ptr")
        foreground := DllCall("user32\GetForegroundWindow", "Ptr")
        foregroundPid := 0
        if foreground
            DllCall("user32\GetWindowThreadProcessId", "Ptr", foreground,
                "UInt*", &foregroundPid, "UInt")
        if !foreground || foregroundPid == DllCall(
                "kernel32\GetCurrentProcessId", "UInt")
            DllCall("user32\SetForegroundWindow", "Ptr", hwnd, "Int")
        focused := DllCall("user32\GetFocus", "Ptr")
        if !focused || (focused != hwnd && DllCall("user32\GetAncestor",
                "Ptr", focused, "UInt", 2, "Ptr") != hwnd) {
            firstTabStop := DllCall("user32\GetNextDlgTabItem", "Ptr", hwnd,
                "Ptr", 0, "Int", false, "Ptr")
            DllCall("user32\SetFocus", "Ptr",
                firstTabStop ? firstTabStop : hwnd, "Ptr")
        }
        return true
    }

    static RefreshPresentedWindow(guiObj, expectedHwnd, *) {
        if !IsObject(guiObj) || !expectedHwnd
            return false
        try currentHwnd := guiObj.Hwnd
        catch
            return false
        if currentHwnd != expectedHwnd
            || !DllCall("user32\IsWindow", "Ptr", expectedHwnd, "Int")
            || !DllCall("user32\IsWindowVisible", "Ptr", expectedHwnd,
                "Int")
            return false
        ; 首次展示已在遮蔽态完成整窗同步绘制，此处仅补刷可见圆角按钮以兜底极少数显卡驱动延迟。
        return RedrawVisibleRoundedButtonsForWindow(expectedHwnd)
    }
}

ShowApplicationWindow(guiObj, options := "", beforeReveal := "") {
    return ApplicationWindowPresenter.Show(guiObj, options, beforeReveal)
}

RefreshRoundedButtonsAfterShow(guiObj) {
    if !IsObject(guiObj)
        return false
    try rootHwnd := guiObj.Hwnd
    catch
        return false
    if !rootHwnd || !IsSet(App) || !IsObject(App.uiInteractions)
        return false
    return RedrawVisibleRoundedButtonsForWindow(rootHwnd)
}

RedrawVisibleRoundedButtonsForWindow(rootHwnd) {
    if !rootHwnd || !IsSet(App) || !IsObject(App.uiInteractions)
        return false
    redrawnAny := false
    for buttonHwnd, state in App.uiInteractions.Buttons {
        if !buttonHwnd || !DllCall("user32\IsWindow", "Ptr", buttonHwnd,
                "Int")
            continue
        try isRounded := state.HasOwnProp("roundedOwnerDraw")
            && state.roundedOwnerDraw
        catch
            isRounded := false
        if !isRounded
            continue
        ancestor := DllCall("user32\GetAncestor", "Ptr", buttonHwnd,
            "UInt", 2, "Ptr")
        if ancestor != rootHwnd
            continue
        if !DllCall("user32\IsWindowVisible", "Ptr", buttonHwnd, "Int")
            continue
        RedrawRoundedButton(buttonHwnd)
        redrawnAny := true
    }
    return redrawnAny
}

OnApplicationWindowActivated(wParam, lParam, message, hwnd) {
    if (wParam & 0xFFFF) == 0 || !hwnd
        return
    rootHwnd := DllCall("user32\GetAncestor", "Ptr", hwnd,
        "UInt", 2, "Ptr")
    if !rootHwnd
        rootHwnd := hwnd
    if rootHwnd == ApplicationWindowPresenter.PresentingHwnd
        return
    processId := 0
    DllCall("user32\GetWindowThreadProcessId", "Ptr", rootHwnd,
        "UInt*", &processId, "UInt")
    if processId != DllCall("kernel32\GetCurrentProcessId", "UInt")
        return
    ; 任务栏还原和其它实例唤起不会经过 Gui.Show。激活消息到达时同步刷新
    ; 当前窗口的可见 owner-draw 按钮，避免它们等到首次鼠标移动才获得重绘。
    RedrawVisibleRoundedButtonsForWindow(rootHwnd)
}

InitializeApplicationWindow(guiObj, fontOptions := "s10",
    fontName := "") {
    ; 应用窗口的标题栏、图标、客户区和正文默认字体必须作为一个整体初始化。
    ; 具体窗口仍可在此之后为标题、按钮或特殊正文切换字号与字族。
    if !IsObject(guiObj)
        return false
    try hwnd := guiObj.Hwnd
    catch
        return false
    if !ApplyNativeWindowTheme(hwnd)
        return false
    SetWindowIcon(hwnd, GetApplicationIconPath())
    guiObj.BackColor := UiThemeService.Color("Window")
    if fontName == ""
        fontName := LocalizationService.GetUiFontName()
    guiObj.SetFont(Trim(fontOptions) " c" UiThemeService.Color("Text"),
        fontName)
    return true
}

class CachedApplicationIconStore {
    static Entries := Map()

    static AcquirePair(iconPath, smallWidth, smallHeight, bigWidth,
        bigHeight) {
        cacheKey := StrLower(iconPath) "|" smallWidth "x" smallHeight "|"
            . bigWidth "x" bigHeight
        if !this.Entries.Has(cacheKey) {
            baseSmall := DllCall("user32\LoadImage", "Ptr", 0,
                "Str", iconPath, "UInt", 1, "Int", smallWidth,
                "Int", smallHeight, "UInt", 0x00000010, "Ptr")
            baseBig := DllCall("user32\LoadImage", "Ptr", 0,
                "Str", iconPath, "UInt", 1, "Int", bigWidth,
                "Int", bigHeight, "UInt", 0x00000010, "Ptr")
            if !baseSmall || !baseBig {
                DestroyIconHandles([baseSmall, baseBig])
                return 0
            }
            this.Entries[cacheKey] := {Small: baseSmall, Big: baseBig}
        }
        cached := this.Entries[cacheKey]
        clonedSmall := DllCall("user32\CopyIcon", "Ptr", cached.Small, "Ptr")
        clonedBig := DllCall("user32\CopyIcon", "Ptr", cached.Big, "Ptr")
        if !clonedSmall || !clonedBig {
            DestroyIconHandles([clonedSmall, clonedBig])
            return 0
        }
        return {Small: clonedSmall, Big: clonedBig}
    }

    static Clear() {
        for _, entry in this.Entries
            DestroyIconHandles([entry.Small, entry.Big])
        this.Entries.Clear()
    }
}

ReleaseCachedApplicationIcons() {
    CachedApplicationIconStore.Clear()
}

SetWindowIcon(hWnd, iconPath) {
    if !hWnd || !DllCall("user32\IsWindow", "Ptr", hWnd, "Int")
        || !FileExist(iconPath)
        return false

    hIconSmall := 0
    hIconBig := 0
    try {
        ; 复用进程内解码过的应用图标模板并按窗口复制独立句柄，避免每次弹窗读盘解析 ICO。
        pair := CachedApplicationIconStore.AcquirePair(iconPath,
            SysGet(49), SysGet(50), SysGet(11), SysGet(12))
        if pair {
            hIconSmall := pair.Small
            hIconBig := pair.Big
        }
    } catch {
        DestroyIconHandles([hIconSmall, hIconBig])
        return false
    }
    if !hIconSmall || !hIconBig {
        DestroyIconHandles([hIconSmall, hIconBig])
        return false
    }

    previousSmall := 0
    smallAssigned := false
    try {
        previousSmall := SendMessage(Win32.WM_SETICON, Win32.ICON_SMALL,
            hIconSmall, , hWnd)
        smallAssigned := true
        SendMessage(Win32.WM_SETICON, Win32.ICON_BIG, hIconBig, , hWnd)
    } catch {
        if smallAssigned && DllCall("user32\IsWindow", "Ptr", hWnd, "Int")
            try SendMessage(Win32.WM_SETICON, Win32.ICON_SMALL,
                previousSmall, , hWnd)
        DestroyIconHandles([hIconSmall, hIconBig])
        return false
    }

    oldHandles := App.iconResources.ReplaceWindowIcons(hWnd,
        [hIconSmall, hIconBig])
    DestroyIconHandles(oldHandles, hIconSmall, hIconBig)
    return true
}

SetDarkListView(hLV) {
    if !hLV
        return
    ; 普通对话框通常会在这次异步重申前完成 Show；主窗口启动阶段更长，
    ; 因而首次可见帧还会在 DWM 遮蔽期间显式重申一次，不能依赖此计时器。
    ApplyDarkListViewTheme(hLV)
    SetTimer(ApplyDarkListViewTheme.Bind(hLV), -100)
}

CreateMainImageList(statusIconIndices) {
    statusIconIndices.Clear()
    imageList := IL_Create(10, 10, 1)
    if !imageList
        return imageList
    iconResources := App.iconResources
    previousMetrics := iconResources.GetMainIconMetrics()
    dpi := 96
    try dpi := DllCall("user32\GetDpiForWindow", "Ptr", Main.gui.Hwnd, "UInt")
    if !dpi
        dpi := 96
    iconResources.UpdateMainIconMetrics(dpi)
    if IsSet(UiScaleService) && UiScaleService.GetFactor() != 1 {
        iconResources.MainIconPixelSize := UiScaleService.Scale(
            iconResources.MainIconPixelSize)
        iconResources.MainIconCellPixelSize := UiScaleService.Scale(
            iconResources.MainIconCellPixelSize)
    }
    iconSizeApplied := false
    try iconSizeApplied := DllCall("comctl32\ImageList_SetIconSize",
        "Ptr", imageList, "Int", iconResources.MainIconCellPixelSize,
        "Int", iconResources.MainIconCellPixelSize, "Int") != 0
    if !iconSizeApplied {
        try IL_Destroy(imageList)
        iconResources.RestoreMainIconMetrics(previousMetrics)
        return 0
    }
    ; 应用图标是主列表的基础能力；状态 SVG 与管理员角标属于增强层。
    ; 单个增强资源异常时保留可用 ImageList，不能让所有应用图标一起消失。
    try AddMainStatusIcons(imageList, statusIconIndices)
    catch {
        statusIconIndices.Clear()
    }
    try AddMainAdminOverlayIcon(imageList)
    return imageList
}

GetShellImageListIcon(filePath, imageListKind) {
    sfi := Buffer(A_PtrSize + 688, 0)
    flags := Win32.SHGFI_SYSICONINDEX
    attributes := 0
    if !FileExist(filePath) {
        flags |= Win32.SHGFI_USEFILEATTRIBUTES
        attributes := Win32.FILE_ATTRIBUTE_NORMAL
    }
    if !DllCall("shell32\SHGetFileInfoW", "WStr", filePath, "UInt", attributes,
        "Ptr", sfi, "UInt", sfi.Size, "UInt", flags, "UPtr")
        return 0

    systemIconIndex := NumGet(sfi, A_PtrSize, "Int")
    return GetSystemImageListIcon(systemIconIndex, imageListKind)
}

GetSystemImageListIcon(systemIconIndex, imageListKind) {
    if systemIconIndex < 0
        return 0
    imageListIid := Buffer(16, 0)
    if DllCall("ole32\CLSIDFromString", "WStr", "{46EB5926-582E-4017-9FDF-E8998DAA0950}",
        "Ptr", imageListIid, "Int") < 0
        return 0

    shellImageList := 0
    hIcon := 0
    try {
        if DllCall("shell32\SHGetImageList", "Int", imageListKind,
            "Ptr", imageListIid, "Ptr*", &shellImageList, "Int") < 0
            || !shellImageList
            return 0
        vtable := NumGet(shellImageList, 0, "Ptr")
        getIcon := NumGet(vtable, 10 * A_PtrSize, "Ptr")
        if DllCall(getIcon, "Ptr", shellImageList,
            "Int", systemIconIndex, "UInt", Win32.ILD_TRANSPARENT,
            "Ptr*", &hIcon, "Int") == 0 {
            resultIcon := hIcon
            hIcon := 0
            return resultIcon
        }
    } catch {
        return 0
    } finally {
        if hIcon
            try DllCall("user32\DestroyIcon", "Ptr", hIcon)
        if shellImageList
            try ReleaseIconComObject(shellImageList)
    }
    return 0
}

GetWindowsStockIcon(stockIconId, imageListKind) {
    ; SHGetStockIconInfo 返回当前 Windows 版本自己的库存图标索引；再从
    ; Jumbo／Extra Large 系统图像列表取源，可避免复制或仿制 UAC 资源。
    structureSize := A_PtrSize == 8 ? 544 : 536
    stockInfo := Buffer(structureSize, 0)
    NumPut("UInt", structureSize, stockInfo, 0)
    try result := DllCall("shell32\SHGetStockIconInfo", "Int", stockIconId,
        "UInt", Win32.SHGSI_SYSICONINDEX, "Ptr", stockInfo, "Int")
    catch
        return 0
    if result < 0
        return 0
    indexOffset := A_PtrSize == 8 ? 16 : 8
    return GetSystemImageListIcon(NumGet(stockInfo, indexOffset, "Int"),
        imageListKind)
}

GetWindowsStockIconHandle(stockIconId) {
    ; 极少数精简系统可能没有可用的高分辨率系统图像列表，最后直接请求
    ; Shell 库存 HICON，仍然保持使用 Windows 官方资源而不是自带仿制图。
    structureSize := A_PtrSize == 8 ? 544 : 536
    stockInfo := Buffer(structureSize, 0)
    NumPut("UInt", structureSize, stockInfo, 0)
    try result := DllCall("shell32\SHGetStockIconInfo", "Int", stockIconId,
        "UInt", Win32.SHGSI_ICON, "Ptr", stockInfo, "Int")
    catch
        return 0
    if result < 0
        return 0
    iconOffset := A_PtrSize == 8 ? 8 : 4
    return NumGet(stockInfo, iconOffset, "Ptr")
}

GetPreferredMainIcon(filePath, &useHighQualityResampling := false) {
    useHighQualityResampling := false
    iconSource := ParseCustomIconSource(filePath)
    sourcePath := iconSource.Path
    if !FileExist(sourcePath) || DirExist(sourcePath)
        return 0
    SplitPath(sourcePath, , , &extension)
    extension := StrLower(extension)
    if extension == "exe" || extension == "ico"
        || extension == "dll" || extension == "cpl" {
        targetSize := App.iconResources.MainIconPixelSize
        preferredSize := SelectHighQualityMainIconSourceSize(targetSize)
        exactIcon := 0
        try exactIcon := extension == "ico"
            ? CreateExactIconFromIco(sourcePath, preferredSize)
            : CreateExactIconFromResourceContainer(sourcePath,
                iconSource.Index, preferredSize)
        if exactIcon {
            useHighQualityResampling := true
            return exactIcon
        }
        fallbackSize := SelectClosestIconSourceSize(targetSize)
        sourceSizes := preferredSize == fallbackSize
            ? [preferredSize] : [preferredSize, fallbackSize]
        ; 无法解析旧式资源容器时才交给系统提取，并保留贴近显示尺寸的回退。
        for sourceSize in sourceSizes {
            hIcon := 0
            iconResourceId := 0
            extractedCount := 0
            try extractedCount := DllCall("user32\PrivateExtractIconsW",
                "WStr", sourcePath, "Int", iconSource.Index,
                "Int", sourceSize, "Int", sourceSize,
                "Ptr*", &hIcon, "UInt*", &iconResourceId,
                "UInt", 1, "UInt", 0, "UInt")
            if extractedCount && hIcon {
                useHighQualityResampling := true
                return hIcon
            }
            if hIcon
                DllCall("user32\DestroyIcon", "Ptr", hIcon)
        }
    }
    return GetShellImageListIcon(sourcePath, Win32.SHIL_EXTRALARGE)
}

SelectClosestIconSourceSize(targetSize) {
    for candidateSize in [16, 20, 24, 32, 40, 48, 64, 96, 128, 256] {
        if candidateSize >= targetSize
            return candidateSize
    }
    return 256
}

SelectHighQualityMainIconSourceSize(targetSize) {
    ; 四倍源尺寸能让圆弧和斜边在高 DPI 下获得稳定的子像素覆盖；资源枚举器
    ; 只会选择文件中真实存在的帧，不会为了满足此尺寸先制造一张放大图。
    return SelectClosestIconSourceSize(Max(targetSize, Ceil(targetSize * 4)))
}

IsFullColorIconCandidate(candidate) {
    return candidate.BitsPerPixel == 0 || candidate.BitsPerPixel >= 24
}

FindPreferredIconCandidateIndex(candidates, preferredSize) {
    bestIndex := 0
    for candidateIndex, candidate in candidates {
        if !bestIndex {
            bestIndex := candidateIndex
            continue
        }
        best := candidates[bestIndex]
        candidateSize := Max(candidate.Width, candidate.Height)
        bestSize := Max(best.Width, best.Height)
        candidateLargeEnough := candidateSize >= preferredSize
        bestLargeEnough := bestSize >= preferredSize
        if candidateLargeEnough != bestLargeEnough {
            if candidateLargeEnough
                bestIndex := candidateIndex
            continue
        }
        if candidateSize != bestSize {
            if (candidateLargeEnough && candidateSize < bestSize)
                || (!candidateLargeEnough && candidateSize > bestSize)
                bestIndex := candidateIndex
            continue
        }
        candidateFullColor := IsFullColorIconCandidate(candidate)
        bestFullColor := IsFullColorIconCandidate(best)
        if candidateFullColor != bestFullColor {
            if candidateFullColor
                bestIndex := candidateIndex
            continue
        }
        if candidate.BitsPerPixel > best.BitsPerPixel
            || (candidate.BitsPerPixel == best.BitsPerPixel
                && candidate.DataSize > best.DataSize)
            bestIndex := candidateIndex
    }
    return bestIndex
}

CreateIconFromResourcePixels(resourcePointer, resourceSize, candidate) {
    if !resourcePointer || resourceSize <= 0
        return 0
    try return DllCall("user32\CreateIconFromResourceEx",
        "Ptr", resourcePointer, "UInt", resourceSize, "Int", true,
        "UInt", 0x00030000, "Int", candidate.Width,
        "Int", candidate.Height, "UInt", 0, "Ptr")
    catch
        return 0
}

CreateExactIconFromIco(filePath, preferredSize) {
    try icoData := FileRead(filePath, "RAW")
    catch
        return 0
    if !IsObject(icoData) || icoData.Size < 22
        || NumGet(icoData, 0, "UShort") != 0
        || NumGet(icoData, 2, "UShort") != 1
        return 0
    entryCount := NumGet(icoData, 4, "UShort")
    if entryCount <= 0 || 6 + entryCount * 16 > icoData.Size
        return 0
    candidates := []
    Loop entryCount {
        entryOffset := 6 + (A_Index - 1) * 16
        width := NumGet(icoData, entryOffset, "UChar")
        height := NumGet(icoData, entryOffset + 1, "UChar")
        dataSize := NumGet(icoData, entryOffset + 8, "UInt")
        dataOffset := NumGet(icoData, entryOffset + 12, "UInt")
        if dataSize <= 0 || dataOffset > icoData.Size
            || dataSize > icoData.Size - dataOffset
            continue
        candidates.Push({
            Width: width ? width : 256,
            Height: height ? height : 256,
            BitsPerPixel: NumGet(icoData, entryOffset + 6, "UShort"),
            DataSize: dataSize,
            DataOffset: dataOffset
        })
    }
    while candidates.Length {
        candidateIndex := FindPreferredIconCandidateIndex(candidates,
            preferredSize)
        if !candidateIndex
            break
        candidate := candidates.RemoveAt(candidateIndex)
        iconHandle := CreateIconFromResourcePixels(
            icoData.Ptr + candidate.DataOffset, candidate.DataSize, candidate)
        if iconHandle
            return iconHandle
    }
    return 0
}

CaptureIconGroupResourceName(names, moduleHandle, resourceType,
    resourceName, context) {
    try names.Push(resourceName <= 0xFFFF
        ? {IsInteger: true, Value: resourceName}
        : {IsInteger: false, Value: StrGet(resourceName, "UTF-16")})
    return true
}

ResolveIconGroupResourceName(moduleHandle, iconIndex) {
    if iconIndex < 0
        return {IsInteger: true, Value: -iconIndex}
    names := []
    callback := CallbackCreate(CaptureIconGroupResourceName.Bind(names), , 4)
    try DllCall("kernel32\EnumResourceNamesW", "Ptr", moduleHandle,
        "Ptr", Win32.RT_GROUP_ICON, "Ptr", callback, "Ptr", 0, "Int")
    finally CallbackFree(callback)
    return iconIndex < names.Length ? names[iconIndex + 1] : 0
}

FindIconResource(moduleHandle, resourceName, resourceType) {
    if !IsObject(resourceName)
        return 0
    try return resourceName.IsInteger
        ? DllCall("kernel32\FindResourceW", "Ptr", moduleHandle,
            "Ptr", resourceName.Value, "Ptr", resourceType, "Ptr")
        : DllCall("kernel32\FindResourceW", "Ptr", moduleHandle,
            "WStr", resourceName.Value, "Ptr", resourceType, "Ptr")
    catch
        return 0
}

CreateExactIconFromResourceContainer(filePath, iconIndex, preferredSize) {
    loadFlags := Win32.LOAD_LIBRARY_AS_DATAFILE
        | Win32.LOAD_LIBRARY_AS_IMAGE_RESOURCE
    try moduleHandle := DllCall("kernel32\LoadLibraryExW", "WStr", filePath,
        "Ptr", 0, "UInt", loadFlags, "Ptr")
    catch
        return 0
    if !moduleHandle
        return 0
    try {
        groupName := ResolveIconGroupResourceName(moduleHandle, iconIndex)
        groupResource := FindIconResource(moduleHandle, groupName,
            Win32.RT_GROUP_ICON)
        if !groupResource
            return 0
        groupSize := DllCall("kernel32\SizeofResource", "Ptr", moduleHandle,
            "Ptr", groupResource, "UInt")
        groupHandle := DllCall("kernel32\LoadResource", "Ptr", moduleHandle,
            "Ptr", groupResource, "Ptr")
        groupPointer := groupHandle
            ? DllCall("kernel32\LockResource", "Ptr", groupHandle, "Ptr") : 0
        if !groupPointer || groupSize < 20
            return 0
        entryCount := NumGet(groupPointer, 4, "UShort")
        if entryCount <= 0 || 6 + entryCount * 14 > groupSize
            return 0
        candidates := []
        Loop entryCount {
            entryOffset := 6 + (A_Index - 1) * 14
            width := NumGet(groupPointer, entryOffset, "UChar")
            height := NumGet(groupPointer, entryOffset + 1, "UChar")
            candidates.Push({
                Width: width ? width : 256,
                Height: height ? height : 256,
                BitsPerPixel: NumGet(groupPointer, entryOffset + 6, "UShort"),
                DataSize: NumGet(groupPointer, entryOffset + 8, "UInt"),
                ResourceId: NumGet(groupPointer, entryOffset + 12, "UShort")
            })
        }
        while candidates.Length {
            candidateIndex := FindPreferredIconCandidateIndex(candidates,
                preferredSize)
            if !candidateIndex
                break
            candidate := candidates.RemoveAt(candidateIndex)
            iconResource := DllCall("kernel32\FindResourceW",
                "Ptr", moduleHandle, "Ptr", candidate.ResourceId,
                "Ptr", Win32.RT_ICON, "Ptr")
            if !iconResource
                continue
            iconSize := DllCall("kernel32\SizeofResource", "Ptr", moduleHandle,
                "Ptr", iconResource, "UInt")
            iconResourceHandle := DllCall("kernel32\LoadResource",
                "Ptr", moduleHandle, "Ptr", iconResource, "Ptr")
            iconPointer := iconResourceHandle
                ? DllCall("kernel32\LockResource", "Ptr", iconResourceHandle,
                    "Ptr") : 0
            iconHandle := CreateIconFromResourcePixels(iconPointer,
                iconSize, candidate)
            if iconHandle
                return iconHandle
        }
        return 0
    } finally DllCall("kernel32\FreeLibrary", "Ptr", moduleHandle)
}

EnsureIconResampler() {
    iconResources := App.iconResources
    if iconResources.GetResamplerFactory()
        return true
    factoryClsid := Buffer(16, 0)
    factoryIid := Buffer(16, 0)
    if DllCall("ole32\CLSIDFromString", "WStr", "{CACAF262-9370-4615-A13B-9F5539DA4C0A}",
        "Ptr", factoryClsid, "Int") < 0
        return false
    if DllCall("ole32\CLSIDFromString", "WStr", "{EC5EC8A9-C395-4314-9C77-54D7A935FF70}",
        "Ptr", factoryIid, "Int") < 0
        return false
    factory := 0
    if DllCall("ole32\CoCreateInstance", "Ptr", factoryClsid, "Ptr", 0,
        "UInt", 1, "Ptr", factoryIid, "Ptr*", &factory, "Int") < 0
        || !factory
        return false
    if iconResources.InstallResamplerFactory(factory)
        return true
    ; 若可重入调用已先安装工厂，释放本次多创建的 COM 引用。
    try ReleaseIconComObject(factory)
    return iconResources.GetResamplerFactory() != 0
}

IsIconResourceContainerExtension(extension) {
    extension := StrLower(Trim(extension))
    return InStr("|exe|dll|cpl|", "|" extension "|") != 0
}

ParseCustomIconSource(source) {
    sourceText := NormalizeTargetPath(String(source))
    result := {Path: sourceText, Index: 0, HasIndex: false}
    if !RegExMatch(sourceText, "s)^(.*),\s*(-?\d+)\s*$", &match)
        return result
    candidatePath := NormalizeTargetPath(Trim(match[1], " `t`r`n`""))
    SplitPath(candidatePath, , , &extension)
    if !IsIconResourceContainerExtension(extension)
        return result
    try iconIndex := Integer(match[2])
    catch
        return result
    result.Path := candidatePath
    result.Index := iconIndex
    result.HasIndex := true
    return result
}

FormatCustomIconSource(filePath, iconIndex := 0,
    includeResourceIndex := false) {
    filePath := NormalizeTargetPath(filePath)
    if filePath == "" || !includeResourceIndex
        return filePath
    try iconIndex := Integer(iconIndex)
    catch
        iconIndex := 0
    return filePath "," iconIndex
}

CustomIconSourceExists(source) {
    iconSource := ParseCustomIconSource(source)
    return iconSource.Path != "" && FileExist(iconSource.Path)
        && !DirExist(iconSource.Path)
}

ConfigureSingleFileDialogInitialPath(fileDialog, initialPath) {
    initialPath := NormalizeTargetPath(initialPath)
    if initialPath == ""
        return
    initialName := ""
    if DirExist(initialPath) {
        initialDirectory := initialPath
    } else {
        SplitPath(initialPath, &initialName, &initialDirectory)
        if !DirExist(initialDirectory)
            return
    }
    shellItemIid := Buffer(16, 0)
    if DllCall("ole32\CLSIDFromString",
        "WStr", "{43826D1E-E718-42EE-BC55-A1E261C37BFE}",
        "Ptr", shellItemIid, "Int") < 0
        return
    shellItem := 0
    try {
        if DllCall("shell32\SHCreateItemFromParsingName",
            "WStr", initialDirectory, "Ptr", 0, "Ptr", shellItemIid,
            "Ptr*", &shellItem, "Int") < 0 || !shellItem
            return
        ComCall(12, fileDialog, "Ptr", shellItem)
        if initialName != ""
            ComCall(15, fileDialog, "Str", initialName)
    } finally {
        if shellItem
            try ObjRelease(shellItem)
    }
}

ReadSingleFileDialogPath(fileDialog, ownerHwnd := 0) {
    if ComCall(3, fileDialog, "Ptr", ownerHwnd, "Int") != 0
        return ""
    shellItem := 0
    pathBuffer := 0
    try {
        ComCall(20, fileDialog, "Ptr*", &shellItem)
        ComCall(5, shellItem, "UInt", 0x80058000,
            "Ptr*", &pathBuffer)
        return pathBuffer ? StrGet(pathBuffer, "UTF-16") : ""
    } finally {
        if pathBuffer
            try DllCall("ole32\CoTaskMemFree", "Ptr", pathBuffer)
        if shellItem
            try ObjRelease(shellItem)
    }
}

BeginNativeDialogThemePreference() {
    themeState := {Callback: 0, PreviousMode: 0, Changed: false}
    if VerCompare(A_OSVersion, "10.0.18362") < 0
        return themeState
    try {
        setPreferredAppMode := UiThemeService.GetUxThemeFunction(135)
        if !setPreferredAppMode
            return themeState
        ; IFileDialog 在创建时读取进程首选主题。短暂使用 ForceDark 或
        ; ForceLight，可让手动主题设置不受 Windows 系统主题牵制。
        preferredMode := UiThemeService.IsDark() ? 2 : 3
        themeState.PreviousMode := DllCall(setPreferredAppMode,
            "Int", preferredMode, "Int")
        themeState.Callback := setPreferredAppMode
        themeState.Changed := true
    }
    return themeState
}

RestoreNativeDialogThemePreference(themeState) {
    if !IsObject(themeState) || !themeState.Changed
        return
    try DllCall(themeState.Callback, "Int", themeState.PreviousMode, "Int")
}

SelectDirectoryWithModernDialog(ownerHwnd := 0, initialDirectory := "",
    prompt := "") {
    return SelectPathWithModernDialog(ownerHwnd, initialDirectory, prompt,
        0x868)
}

SelectPathWithModernDialog(ownerHwnd, initialPath, prompt, options,
    filterName := "", filterPattern := "") {
    themeState := BeginNativeDialogThemePreference()
    try {
        fileDialog := ComObject(
            "{DC1C5A9C-E88A-4DDE-A5A1-60F82A20AEF7}",
            "{D57C7288-D4AD-4768-BE02-9D969532D960}")
        ComCall(9, fileDialog, "UInt", options)
        if filterPattern != "" {
            filterSpec := Buffer(A_PtrSize * 2, 0)
            NumPut("Ptr", StrPtr(filterName), filterSpec, 0)
            NumPut("Ptr", StrPtr(filterPattern), filterSpec, A_PtrSize)
            ComCall(4, fileDialog, "UInt", 1, "Ptr", filterSpec)
        }
        if prompt != ""
            ComCall(17, fileDialog, "Str", prompt)
        ConfigureSingleFileDialogInitialPath(fileDialog, initialPath)
        return ReadSingleFileDialogPath(fileDialog, ownerHwnd)
    } catch {
        return ""
    } finally {
        RestoreNativeDialogThemePreference(themeState)
    }
}

SelectFileWithNamedFilter(ownerHwnd, initialPath, prompt,
    filterName, filterPattern) {
    ; 文件选择器要求使用文件系统路径，并同时校验父路径与目标文件确实存在。
    return SelectPathWithModernDialog(ownerHwnd, initialPath, prompt,
        0x1840, filterName, filterPattern)
}

PickCustomIconResource(ownerHwnd, filePath, initialIndex := 0) {
    filePath := NormalizeTargetPath(filePath)
    if filePath == "" || !FileExist(filePath) || DirExist(filePath)
        return ""
    capacity := 32768
    pathBuffer := Buffer(capacity * 2, 0)
    StrPut(filePath, pathBuffer, "UTF-16")
    try iconIndex := Integer(initialIndex)
    catch
        iconIndex := 0
    try selected := DllCall("shell32\PickIconDlg", "Ptr", ownerHwnd,
        "Ptr", pathBuffer, "UInt", capacity, "Int*", &iconIndex, "Int")
    catch
        return ""
    if !selected
        return ""
    selectedPath := NormalizeTargetPath(StrGet(pathBuffer, "UTF-16"))
    if selectedPath == "" || !FileExist(selectedPath)
        return ""
    return FormatCustomIconSource(selectedPath, iconIndex, true)
}

GetCustomIconSourceExtension(filePath) {
    iconSource := ParseCustomIconSource(filePath)
    SplitPath(iconSource.Path, , , &extension)
    return StrLower(Trim(extension))
}

IsRasterImageIconExtension(extension) {
    extension := StrLower(Trim(extension))
    return InStr("|png|jpg|jpeg|jpe|jfif|bmp|gif|tif|tiff|webp|",
        "|" extension "|") != 0
}

IsSupportedCustomIconSource(filePath) {
    extension := GetCustomIconSourceExtension(filePath)
    return IsRasterImageIconExtension(extension)
        || InStr("|ico|exe|dll|cpl|lnk|svg|ani|",
            "|" extension "|") != 0
}

CreatePaddedIconFromPremultipliedPixels(pixelBuffer, pixelWidth,
    pixelHeight, cellSize, offsetX := "", offsetY := "") {
    if !IsObject(pixelBuffer) || pixelWidth <= 0 || pixelHeight <= 0
        || cellSize < pixelWidth || cellSize < pixelHeight
        return 0
    screenDC := DllCall("user32\GetDC", "Ptr", 0, "Ptr")
    colorBitmap := 0
    maskBitmap := 0
    try {
        if !screenDC
            return 0
        bitmapInfo := Buffer(40, 0)
        NumPut("UInt", 40, bitmapInfo, 0)
        NumPut("Int", cellSize, bitmapInfo, 4)
        NumPut("Int", -cellSize, bitmapInfo, 8)
        NumPut("UShort", 1, bitmapInfo, 12)
        NumPut("UShort", 32, bitmapInfo, 14)
        colorBits := 0
        colorBitmap := DllCall("gdi32\CreateDIBSection", "Ptr", screenDC,
            "Ptr", bitmapInfo, "UInt", 0, "Ptr*", &colorBits,
            "Ptr", 0, "UInt", 0, "Ptr")
        if !colorBitmap || !colorBits
            return 0

        DllCall("ntdll\RtlZeroMemory", "Ptr", colorBits,
            "UPtr", cellSize * cellSize * 4)
        ; 两个方向独立解析：状态图标只覆盖纵向位置时，横向仍保持自动
        ; 居中。旧实现会把空横坐标交给 Integer()，导致整个图标创建失败。
        try {
            offsetX := offsetX == ""
                ? Floor((cellSize - pixelWidth) / 2) : Integer(offsetX)
            offsetY := offsetY == ""
                ? Floor((cellSize - pixelHeight) / 2) : Integer(offsetY)
        } catch {
            return 0
        }
        if offsetX < 0 || offsetY < 0
            || offsetX + pixelWidth > cellSize
            || offsetY + pixelHeight > cellSize
            return 0
        Loop pixelHeight {
            row := A_Index - 1
            destination := colorBits
                + ((offsetY + row) * cellSize + offsetX) * 4
            source := pixelBuffer.Ptr + row * pixelWidth * 4
            DllCall("ntdll\RtlMoveMemory", "Ptr", destination,
                "Ptr", source, "UPtr", pixelWidth * 4)
        }
        maskBitmap := CreateIconMaskFromAlpha(screenDC, colorBits,
            cellSize, cellSize)
        if !maskBitmap
            return 0
        iconInfo := Buffer(A_PtrSize == 8 ? 32 : 20, 0)
        NumPut("Int", 1, iconInfo, 0)
        bitmapOffset := A_PtrSize == 8 ? 16 : 12
        NumPut("Ptr", maskBitmap, iconInfo, bitmapOffset)
        NumPut("Ptr", colorBitmap, iconInfo, bitmapOffset + A_PtrSize)
        return DllCall("user32\CreateIconIndirect", "Ptr", iconInfo, "Ptr")
    } finally {
        if maskBitmap
            try DllCall("gdi32\DeleteObject", "Ptr", maskBitmap)
        if colorBitmap
            try DllCall("gdi32\DeleteObject", "Ptr", colorBitmap)
        if screenDC
            try DllCall("user32\ReleaseDC", "Ptr", 0, "Ptr", screenDC)
    }
}

EnqueueLightMattePixel(pixelBuffer, matteMask, queue, pixelIndex,
    backgroundBlue, backgroundGreen, backgroundRed, tolerance) {
    if pixelIndex < 0 || pixelIndex >= matteMask.Size
        || NumGet(matteMask, pixelIndex, "UChar")
        return false
    offset := pixelIndex * 4
    if NumGet(pixelBuffer, offset + 3, "UChar") < 250
        return false
    distance := Max(
        Abs(NumGet(pixelBuffer, offset, "UChar") - backgroundBlue),
        Abs(NumGet(pixelBuffer, offset + 1, "UChar") - backgroundGreen),
        Abs(NumGet(pixelBuffer, offset + 2, "UChar") - backgroundRed))
    if distance > tolerance
        return false
    NumPut("UChar", 1, matteMask, pixelIndex)
    queue.Push(pixelIndex)
    return true
}

RemoveConnectedLightMatte(pixelBuffer, width, height) {
    if !IsObject(pixelBuffer) || width <= 1 || height <= 1
        return false
    cornerOffsets := [0, (width - 1) * 4,
        (height - 1) * width * 4,
        (width * height - 1) * 4]
    blueTotal := 0
    greenTotal := 0
    redTotal := 0
    for offset in cornerOffsets {
        if NumGet(pixelBuffer, offset + 3, "UChar") < 250
            return false
        blue := NumGet(pixelBuffer, offset, "UChar")
        green := NumGet(pixelBuffer, offset + 1, "UChar")
        red := NumGet(pixelBuffer, offset + 2, "UChar")
        if Min(blue, green, red) < 245
            return false
        blueTotal += blue
        greenTotal += green
        redTotal += red
    }
    backgroundBlue := Round(blueTotal / cornerOffsets.Length)
    backgroundGreen := Round(greenTotal / cornerOffsets.Length)
    backgroundRed := Round(redTotal / cornerOffsets.Length)
    for offset in cornerOffsets {
        if Max(
            Abs(NumGet(pixelBuffer, offset, "UChar") - backgroundBlue),
            Abs(NumGet(pixelBuffer, offset + 1, "UChar") - backgroundGreen),
            Abs(NumGet(pixelBuffer, offset + 2, "UChar") - backgroundRed)) > 8
            return false
    }

    ; 只沿边缘清理近白色像素；较深的描边必须成为阻断边界，避免
    ; 洪泛进入图标内部的银白面板或高光区域。
    tolerance := 32
    matteMask := Buffer(width * height, 0)
    queue := []
    enqueue := (pixelIndex) => EnqueueLightMattePixel(pixelBuffer,
        matteMask, queue, pixelIndex, backgroundBlue, backgroundGreen,
        backgroundRed, tolerance)
    Loop width {
        x := A_Index - 1
        enqueue(x)
        enqueue((height - 1) * width + x)
    }
    Loop height {
        y := A_Index - 1
        enqueue(y * width)
        enqueue(y * width + width - 1)
    }
    queueIndex := 1
    while queueIndex <= queue.Length {
        pixelIndex := queue[queueIndex++]
        x := Mod(pixelIndex, width)
        if x > 0
            enqueue(pixelIndex - 1)
        if x + 1 < width
            enqueue(pixelIndex + 1)
        if pixelIndex >= width
            enqueue(pixelIndex - width)
        if pixelIndex + width < width * height
            enqueue(pixelIndex + width)
    }
    for pixelIndex in queue {
        offset := pixelIndex * 4
        inputBlue := NumGet(pixelBuffer, offset, "UChar")
        inputGreen := NumGet(pixelBuffer, offset + 1, "UChar")
        inputRed := NumGet(pixelBuffer, offset + 2, "UChar")
        outputAlpha := Max(
            Abs(inputBlue - backgroundBlue),
            Abs(inputGreen - backgroundGreen),
            Abs(inputRed - backgroundRed))
        inverseAlpha := 255 - outputAlpha
        outputBlue := Max(0, Min(outputAlpha,
            Round(inputBlue - backgroundBlue * inverseAlpha / 255)))
        outputGreen := Max(0, Min(outputAlpha,
            Round(inputGreen - backgroundGreen * inverseAlpha / 255)))
        outputRed := Max(0, Min(outputAlpha,
            Round(inputRed - backgroundRed * inverseAlpha / 255)))
        NumPut("UChar", outputBlue, pixelBuffer, offset)
        NumPut("UChar", outputGreen, pixelBuffer, offset + 1)
        NumPut("UChar", outputRed, pixelBuffer, offset + 2)
        NumPut("UChar", outputAlpha, pixelBuffer, offset + 3)
    }
    return queue.Length > 0
}

CreatePaddedIconFromWicSource(wicSource, sourceWidth, sourceHeight,
    iconSize, cellSize, removeLightMatte := false, offsetX := "",
    offsetY := "") {
    if !wicSource || sourceWidth <= 0 || sourceHeight <= 0
        || iconSize <= 0 || cellSize < iconSize || !EnsureIconResampler()
        return 0
    resamplerFactory := App.iconResources.GetResamplerFactory()
    if !resamplerFactory
        return 0

    scale := Min(iconSize / sourceWidth, iconSize / sourceHeight)
    scaledWidth := Max(1, Min(iconSize, Round(sourceWidth * scale)))
    scaledHeight := Max(1, Min(iconSize, Round(sourceHeight * scale)))
    wicScaler := 0
    try {
        factoryVtable := NumGet(resamplerFactory, 0, "Ptr")
        createScaler := NumGet(factoryVtable, 11 * A_PtrSize, "Ptr")
        if DllCall(createScaler, "Ptr", resamplerFactory,
            "Ptr*", &wicScaler, "Int") < 0 || !wicScaler
            return 0
        scalerVtable := NumGet(wicScaler, 0, "Ptr")
        initializeScaler := NumGet(scalerVtable, 8 * A_PtrSize, "Ptr")
        interpolationMode := (scaledWidth < sourceWidth
            || scaledHeight < sourceHeight) ? 3 : 2
        if DllCall(initializeScaler, "Ptr", wicScaler, "Ptr", wicSource,
            "UInt", scaledWidth, "UInt", scaledHeight,
            "Int", interpolationMode, "Int") < 0
            return 0
        scaledPixels := Buffer(scaledWidth * scaledHeight * 4, 0)
        copyPixels := NumGet(scalerVtable, 7 * A_PtrSize, "Ptr")
        if DllCall(copyPixels, "Ptr", wicScaler, "Ptr", 0,
            "UInt", scaledWidth * 4, "UInt", scaledPixels.Size,
            "Ptr", scaledPixels, "Int") < 0
            return 0
        if removeLightMatte
            RemoveConnectedLightMatte(scaledPixels, scaledWidth,
                scaledHeight)
        ; offset 表示 iconSize 布局框在单元格中的左上角。某一方向留空时，
        ; 该方向独立采用默认居中，不能因另一方向显式偏移而退回到左上角。
        try {
            positionedX := (offsetX == ""
                ? Floor((cellSize - iconSize) / 2) : Integer(offsetX))
                + Floor((iconSize - scaledWidth) / 2)
            positionedY := (offsetY == ""
                ? Floor((cellSize - iconSize) / 2) : Integer(offsetY))
                + Floor((iconSize - scaledHeight) / 2)
        } catch {
            return 0
        }
        return CreatePaddedIconFromPremultipliedPixels(scaledPixels,
            scaledWidth, scaledHeight, cellSize, positionedX, positionedY)
    } finally {
        try ReleaseIconComObject(wicScaler)
    }
}

CreateWicDecodedPaddedIcon(filePath, iconSize, cellSize,
    removeLightMatte := false) {
    if !EnsureIconResampler()
        return 0
    resamplerFactory := App.iconResources.GetResamplerFactory()
    decoder := 0
    frame := 0
    converter := 0
    try {
        factoryVtable := NumGet(resamplerFactory, 0, "Ptr")
        createDecoderFromFilename := NumGet(factoryVtable,
            3 * A_PtrSize, "Ptr")
        if DllCall(createDecoderFromFilename, "Ptr", resamplerFactory,
            "WStr", filePath, "Ptr", 0, "UInt", Win32.GENERIC_READ,
            "Int", 1, "Ptr*", &decoder, "Int") < 0 || !decoder
            return 0
        decoderVtable := NumGet(decoder, 0, "Ptr")
        getFrame := NumGet(decoderVtable, 13 * A_PtrSize, "Ptr")
        if DllCall(getFrame, "Ptr", decoder, "UInt", 0,
            "Ptr*", &frame, "Int") < 0 || !frame
            return 0

        createFormatConverter := NumGet(factoryVtable,
            10 * A_PtrSize, "Ptr")
        if DllCall(createFormatConverter, "Ptr", resamplerFactory,
            "Ptr*", &converter, "Int") < 0 || !converter
            return 0
        pixelFormat := Buffer(16, 0)
        if DllCall("ole32\CLSIDFromString",
            "WStr", "{6FDDC324-4E03-4BFE-B185-3D77768DC910}",
            "Ptr", pixelFormat, "Int") < 0
            return 0
        converterVtable := NumGet(converter, 0, "Ptr")
        initializeConverter := NumGet(converterVtable,
            8 * A_PtrSize, "Ptr")
        if DllCall(initializeConverter, "Ptr", converter, "Ptr", frame,
            "Ptr", pixelFormat, "Int", 0, "Ptr", 0, "Double", 0.0,
            "Int", 0, "Int") < 0
            return 0
        getSize := NumGet(converterVtable, 3 * A_PtrSize, "Ptr")
        sourceWidth := 0
        sourceHeight := 0
        if DllCall(getSize, "Ptr", converter, "UInt*", &sourceWidth,
            "UInt*", &sourceHeight, "Int") < 0
            return 0
        return CreatePaddedIconFromWicSource(converter, sourceWidth,
            sourceHeight, iconSize, cellSize, removeLightMatte)
    } finally {
        try ReleaseIconComObject(converter)
        try ReleaseIconComObject(frame)
        try ReleaseIconComObject(decoder)
    }
}

RemoveShellThumbnailMatte(pixelBuffer, width, height) {
    if !IsObject(pixelBuffer) || width <= 0 || height <= 0
        return false
    cornerOffsets := [0, (width - 1) * 4,
        (height - 1) * width * 4,
        ((height - 1) * width + width - 1) * 4]
    backgroundOffset := cornerOffsets[1]
    backgroundAlpha := 255
    for cornerOffset in cornerOffsets {
        cornerAlpha := NumGet(pixelBuffer, cornerOffset + 3, "UChar")
        if cornerAlpha < backgroundAlpha {
            backgroundAlpha := cornerAlpha
            backgroundOffset := cornerOffset
        }
    }
    ; Shell 的 SVG 缩略图会合成在半透明主题底色上。四角均接近
    ; 完全不透明时应视为图像自身背景，不能误抠除。
    if backgroundAlpha >= 250
        return false
    backgroundBlue := NumGet(pixelBuffer, backgroundOffset, "UChar")
    backgroundGreen := NumGet(pixelBuffer, backgroundOffset + 1, "UChar")
    backgroundRed := NumGet(pixelBuffer, backgroundOffset + 2, "UChar")
    denominator := 255 - backgroundAlpha
    Loop width * height {
        pixelOffset := (A_Index - 1) * 4
        inputAlpha := NumGet(pixelBuffer, pixelOffset + 3, "UChar")
        outputAlpha := Max(0, Min(255,
            Round((inputAlpha - backgroundAlpha) * 255 / denominator)))
        inverseAlpha := 255 - outputAlpha
        outputBlue := Max(0, Min(outputAlpha,
            Round(NumGet(pixelBuffer, pixelOffset, "UChar")
                - backgroundBlue * inverseAlpha / 255)))
        outputGreen := Max(0, Min(outputAlpha,
            Round(NumGet(pixelBuffer, pixelOffset + 1, "UChar")
                - backgroundGreen * inverseAlpha / 255)))
        outputRed := Max(0, Min(outputAlpha,
            Round(NumGet(pixelBuffer, pixelOffset + 2, "UChar")
                - backgroundRed * inverseAlpha / 255)))
        NumPut("UChar", outputBlue, pixelBuffer, pixelOffset)
        NumPut("UChar", outputGreen, pixelBuffer, pixelOffset + 1)
        NumPut("UChar", outputRed, pixelBuffer, pixelOffset + 2)
        NumPut("UChar", outputAlpha, pixelBuffer, pixelOffset + 3)
    }
    return true
}

ConvertSvgLengthToPixels(value, unit) {
    try value := Float(value)
    catch
        return 0
    if value <= 0
        return 0
    unit := StrLower(Trim(unit))
    switch unit {
        case "", "px": return value
        case "in": return value * 96
        case "cm": return value * 96 / 2.54
        case "mm": return value * 96 / 25.4
        case "q": return value * 96 / 101.6
        case "pt": return value * 96 / 72
        case "pc": return value * 16
    }
    ; 百分比、em、rem 等长度依赖外部布局环境，不能作为独立图标尺寸。
    return 0
}

GetSvgIntrinsicAspectRatio(filePath) {
    svgFile := 0
    try {
        svgFile := FileOpen(filePath, "r", "UTF-8")
        if !svgFile
            return 1
        ; 根元素及其尺寸通常位于文件开头；设上限避免异常大文件阻塞 UI。
        svgPrefix := svgFile.Read(131072)
    } catch {
        return 1
    } finally {
        if svgFile
            try svgFile.Close()
    }
    if !RegExMatch(svgPrefix, "is)<svg\b([^>]*)>", &rootMatch)
        return 1
    rootAttributes := rootMatch[1]
    lengthPattern := "i)\b{1}\s*=\s*[\x22']\s*"
        . "([+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:e[+-]?\d+)?)"
        . "\s*([a-z%]*)"
    width := 0
    height := 0
    if RegExMatch(rootAttributes, Format(lengthPattern, "width"),
        &widthMatch)
        width := ConvertSvgLengthToPixels(widthMatch[1], widthMatch[2])
    if RegExMatch(rootAttributes, Format(lengthPattern, "height"),
        &heightMatch)
        height := ConvertSvgLengthToPixels(heightMatch[1], heightMatch[2])
    if width > 0 && height > 0
        return Max(0.01, Min(100, width / height))

    if RegExMatch(rootAttributes,
        "i)\bviewBox\s*=\s*[\x22']\s*([^\x22']+)[\x22']",
        &viewBoxMatch) {
        viewBoxText := RegExReplace(Trim(viewBoxMatch[1]), "[,\s]+", " ")
        viewBoxParts := StrSplit(viewBoxText, " ")
        if viewBoxParts.Length == 4 {
            try viewBoxWidth := Float(viewBoxParts[3])
            catch
                viewBoxWidth := 0
            try viewBoxHeight := Float(viewBoxParts[4])
            catch
                viewBoxHeight := 0
            if viewBoxWidth > 0 && viewBoxHeight > 0
                return Max(0.01, Min(100, viewBoxWidth / viewBoxHeight))
        }
    }
    return 1
}

CopyShellBitmapPixels(bitmapObject, sourceWidth, sourceHeight,
    destinationPixels) {
    sourceBitsOffset := A_PtrSize == 8 ? 24 : 20
    sourceBits := NumGet(bitmapObject, sourceBitsOffset, "Ptr")
    sourceStride := Abs(NumGet(bitmapObject, 12, "Int"))
    dibHeaderOffset := A_PtrSize == 8 ? 32 : 24
    dibHeight := NumGet(bitmapObject, dibHeaderOffset + 8, "Int")
    if !sourceBits || sourceStride < sourceWidth * 4
        return false
    sourceIsTopDown := dibHeight < 0
    Loop sourceHeight {
        destinationRow := A_Index - 1
        sourceRow := sourceIsTopDown ? destinationRow
            : sourceHeight - destinationRow - 1
        DllCall("ntdll\RtlMoveMemory",
            "Ptr", destinationPixels.Ptr + destinationRow * sourceWidth * 4,
            "Ptr", sourceBits + sourceRow * sourceStride,
            "UPtr", sourceWidth * 4)
    }
    return true
}

GetShellThumbnailPixelSnapshot(filePath, preferredSize) {
    imageFactoryIid := Buffer(16, 0)
    if DllCall("ole32\CLSIDFromString",
        "WStr", "{BCC18B79-BA16-442F-80C4-8A59C30C463B}",
        "Ptr", imageFactoryIid, "Int") < 0
        return 0
    imageFactory := 0
    thumbnailBitmap := 0
    screenDC := 0
    try {
        if DllCall("shell32\SHCreateItemFromParsingName", "WStr", filePath,
            "Ptr", 0, "Ptr", imageFactoryIid, "Ptr*", &imageFactory,
            "Int") < 0 || !imageFactory
            return 0
        sourceSize := Max(128, Min(256, preferredSize))
        packedSize := (sourceSize & 0xFFFFFFFF)
            | ((sourceSize & 0xFFFFFFFF) << 32)
        imageFactoryVtable := NumGet(imageFactory, 0, "Ptr")
        getImage := NumGet(imageFactoryVtable, 3 * A_PtrSize, "Ptr")
        flags := Win32.SIIGBF_THUMBNAILONLY
            | Win32.SIIGBF_BIGGERSIZEOK | Win32.SIIGBF_SCALEUP
        if DllCall(getImage, "Ptr", imageFactory, "Int64", packedSize,
            "UInt", flags, "Ptr*", &thumbnailBitmap, "Int") < 0
            || !thumbnailBitmap
            return 0

        ; 读取完整 DIBSECTION，优先复制原始 Alpha。GetDIBits 会在部分
        ; Shell 缩略图上把半透明背景展平为不透明像素。
        bitmapObject := Buffer(A_PtrSize == 8 ? 104 : 84, 0)
        if !DllCall("gdi32\GetObjectW", "Ptr", thumbnailBitmap,
            "Int", bitmapObject.Size, "Ptr", bitmapObject)
            return 0
        sourceWidth := NumGet(bitmapObject, 4, "Int")
        sourceHeight := Abs(NumGet(bitmapObject, 8, "Int"))
        if sourceWidth <= 0 || sourceHeight <= 0
            return 0
        sourceInfo := Buffer(40, 0)
        NumPut("UInt", 40, sourceInfo, 0)
        NumPut("Int", sourceWidth, sourceInfo, 4)
        NumPut("Int", -sourceHeight, sourceInfo, 8)
        NumPut("UShort", 1, sourceInfo, 12)
        NumPut("UShort", 32, sourceInfo, 14)
        sourcePixels := Buffer(sourceWidth * sourceHeight * 4, 0)
        if !CopyShellBitmapPixels(bitmapObject, sourceWidth, sourceHeight,
            sourcePixels) {
            screenDC := DllCall("user32\GetDC", "Ptr", 0, "Ptr")
            if !screenDC || !DllCall("gdi32\GetDIBits", "Ptr", screenDC,
                "Ptr", thumbnailBitmap, "UInt", 0, "UInt", sourceHeight,
                "Ptr", sourcePixels, "Ptr", sourceInfo, "UInt", 0)
                return 0
        }
        return {Width: sourceWidth, Height: sourceHeight,
            Pixels: sourcePixels}
    } finally {
        if screenDC
            try DllCall("user32\ReleaseDC", "Ptr", 0, "Ptr", screenDC)
        if thumbnailBitmap
            try DllCall("gdi32\DeleteObject", "Ptr", thumbnailBitmap)
        try ReleaseIconComObject(imageFactory)
    }
}

CreatePixelSnapshotPaddedIcon(snapshot, iconSize, cellSize,
    desiredAspectRatio := 0, offsetX := "", offsetY := "") {
    if !IsObject(snapshot) || !snapshot.HasOwnProp("Width")
        || !snapshot.HasOwnProp("Height") || !snapshot.HasOwnProp("Pixels")
        || snapshot.Width <= 0 || snapshot.Height <= 0
        || !EnsureIconResampler()
        return 0
    resamplerFactory := App.iconResources.GetResamplerFactory()
    pixelFormat := Buffer(16, 0)
    if DllCall("ole32\CLSIDFromString",
        "WStr", "{6FDDC324-4E03-4BFE-B185-3D77768DC910}",
        "Ptr", pixelFormat, "Int") < 0
        return 0
    wicSource := 0
    try {
        factoryVtable := NumGet(resamplerFactory, 0, "Ptr")
        createFromMemory := NumGet(factoryVtable, 20 * A_PtrSize, "Ptr")
        if DllCall(createFromMemory, "Ptr", resamplerFactory,
            "UInt", snapshot.Width, "UInt", snapshot.Height,
            "Ptr", pixelFormat, "UInt", snapshot.Width * 4,
            "UInt", snapshot.Pixels.Size, "Ptr", snapshot.Pixels,
            "Ptr*", &wicSource, "Int") < 0 || !wicSource
            return 0
        layoutWidth := snapshot.Width
        layoutHeight := snapshot.Height
        if desiredAspectRatio > 0
            layoutWidth := layoutHeight * desiredAspectRatio
        return CreatePaddedIconFromWicSource(wicSource, layoutWidth,
            layoutHeight, iconSize, cellSize, false, offsetX, offsetY)
    } finally {
        try ReleaseIconComObject(wicSource)
    }
}

CreateShellThumbnailPaddedIcon(filePath, iconSize, cellSize,
    desiredAspectRatio := 0) {
    snapshot := GetShellThumbnailPixelSnapshot(filePath,
        Max(128, Min(256, iconSize * 4)))
    if !snapshot
        return 0
    RemoveShellThumbnailMatte(snapshot.Pixels, snapshot.Width,
        snapshot.Height)
    return CreatePixelSnapshotPaddedIcon(snapshot, iconSize, cellSize,
        desiredAspectRatio)
}

CreateSvgBackdropVariant(svgText, backgroundColor) {
    background := '<rect x="-10%" y="-10%" width="120%" height="120%" '
        . 'style="fill:#' backgroundColor
        . '!important;stroke:none!important;opacity:1!important"/>'
    variant := RegExReplace(svgText, "is)(<svg\b[^>]*>)",
        "$1" background, &replacementCount, 1)
    return replacementCount == 1 ? variant : ""
}

IsShellMatteCandidate(blackPixels, whitePixels, offset,
    blackReference, whiteReference) {
    if Abs(NumGet(blackPixels, offset, "UChar") - blackReference[1]) > 10
        || Abs(NumGet(blackPixels, offset + 1, "UChar")
            - blackReference[2]) > 10
        || Abs(NumGet(blackPixels, offset + 2, "UChar")
            - blackReference[3]) > 10
        || Abs(NumGet(whitePixels, offset, "UChar")
            - whiteReference[1]) > 10
        || Abs(NumGet(whitePixels, offset + 1, "UChar")
            - whiteReference[2]) > 10
        || Abs(NumGet(whitePixels, offset + 2, "UChar")
            - whiteReference[3]) > 10
        return false
    return Abs(NumGet(whitePixels, offset, "UChar")
            - NumGet(blackPixels, offset, "UChar"))
        + Abs(NumGet(whitePixels, offset + 1, "UChar")
            - NumGet(blackPixels, offset + 1, "UChar"))
        + Abs(NumGet(whitePixels, offset + 2, "UChar")
            - NumGet(blackPixels, offset + 2, "UChar")) <= 12
}

BuildShellMatteMask(blackSnapshot, whiteSnapshot) {
    width := blackSnapshot.Width
    height := blackSnapshot.Height
    pixelCount := width * height
    matteMask := Buffer(pixelCount, 0)
    blackReference := [
        NumGet(blackSnapshot.Pixels, 0, "UChar"),
        NumGet(blackSnapshot.Pixels, 1, "UChar"),
        NumGet(blackSnapshot.Pixels, 2, "UChar")]
    whiteReference := [
        NumGet(whiteSnapshot.Pixels, 0, "UChar"),
        NumGet(whiteSnapshot.Pixels, 1, "UChar"),
        NumGet(whiteSnapshot.Pixels, 2, "UChar")]
    queue := []
    enqueueCandidate := (pixelIndex) => (
        pixelIndex >= 0 && pixelIndex < pixelCount
        && !NumGet(matteMask, pixelIndex, "UChar")
        && IsShellMatteCandidate(blackSnapshot.Pixels,
            whiteSnapshot.Pixels, pixelIndex * 4,
            blackReference, whiteReference)
        ? (NumPut("UChar", 1, matteMask, pixelIndex),
            queue.Push(pixelIndex))
        : 0)
    Loop width {
        x := A_Index - 1
        enqueueCandidate(x)
        enqueueCandidate((height - 1) * width + x)
    }
    Loop height {
        y := A_Index - 1
        enqueueCandidate(y * width)
        enqueueCandidate(y * width + width - 1)
    }
    queueIndex := 1
    while queueIndex <= queue.Length {
        pixelIndex := queue[queueIndex++]
        x := Mod(pixelIndex, width)
        if x > 0
            enqueueCandidate(pixelIndex - 1)
        if x + 1 < width
            enqueueCandidate(pixelIndex + 1)
        if pixelIndex >= width
            enqueueCandidate(pixelIndex - width)
        if pixelIndex + width < pixelCount
            enqueueCandidate(pixelIndex + width)
    }
    return matteMask
}

RecoverSvgPixelsFromBackdrops(blackSnapshot, whiteSnapshot) {
    if !IsObject(blackSnapshot) || !IsObject(whiteSnapshot)
        || blackSnapshot.Width != whiteSnapshot.Width
        || blackSnapshot.Height != whiteSnapshot.Height
        return ""
    width := blackSnapshot.Width
    height := blackSnapshot.Height
    changedPixels := 0
    Loop width * height {
        offset := (A_Index - 1) * 4
        difference := Abs(NumGet(blackSnapshot.Pixels,
            offset, "UChar") - NumGet(whiteSnapshot.Pixels,
            offset, "UChar"))
            + Abs(NumGet(blackSnapshot.Pixels,
                offset + 1, "UChar") - NumGet(whiteSnapshot.Pixels,
                offset + 1, "UChar"))
            + Abs(NumGet(blackSnapshot.Pixels,
                offset + 2, "UChar") - NumGet(whiteSnapshot.Pixels,
                offset + 2, "UChar"))
        if difference >= 60
            changedPixels++
    }
    ; 有些 Shell SVG 处理器会无视文件内容，始终返回白页类型图标。
    ; 黑白底派生文件若连 5% 像素都没有明显变化，得到的不是 SVG 渲染。
    if changedPixels < Max(16, Floor(width * height * 0.05))
        return ""
    recoveredPixels := Buffer(width * height * 4, 0)
    matteMask := BuildShellMatteMask(blackSnapshot, whiteSnapshot)
    Loop width * height {
        pixelIndex := A_Index - 1
        if NumGet(matteMask, pixelIndex, "UChar")
            continue
        offset := pixelIndex * 4
        blackBlue := NumGet(blackSnapshot.Pixels, offset, "UChar")
        blackGreen := NumGet(blackSnapshot.Pixels, offset + 1, "UChar")
        blackRed := NumGet(blackSnapshot.Pixels, offset + 2, "UChar")
        whiteBlue := NumGet(whiteSnapshot.Pixels, offset, "UChar")
        whiteGreen := NumGet(whiteSnapshot.Pixels, offset + 1, "UChar")
        whiteRed := NumGet(whiteSnapshot.Pixels, offset + 2, "UChar")
        inverseAlpha := Round((Max(0, whiteBlue - blackBlue)
            + Max(0, whiteGreen - blackGreen)
            + Max(0, whiteRed - blackRed)) / 3)
        alpha := Max(0, Min(255, 255 - inverseAlpha))
        if alpha <= 3
            continue
        if alpha >= 252
            alpha := 255
        NumPut("UChar", Min(alpha, blackBlue), recoveredPixels, offset)
        NumPut("UChar", Min(alpha, blackGreen), recoveredPixels, offset + 1)
        NumPut("UChar", Min(alpha, blackRed), recoveredPixels, offset + 2)
        NumPut("UChar", alpha, recoveredPixels, offset + 3)
    }
    return {Width: width, Height: height, Pixels: recoveredPixels}
}

CreateShellSvgPaddedIcon(filePath, iconSize, cellSize, offsetX := "",
    offsetY := "") {
    try {
        if FileGetSize(filePath) > 16 * 1024 * 1024
            return 0
        svgText := FileRead(filePath, "UTF-8")
    } catch {
        return 0
    }
    ; 派生图像使用不透明黑白底渲染。两次结果的通道差可恢复原始
    ; Alpha，避免 Shell 对透明 SVG 叠加随位置变化的深色主题底纹。
    blackVariant := CreateSvgBackdropVariant(svgText, "000000")
    whiteVariant := CreateSvgBackdropVariant(svgText, "FFFFFF")
    if blackVariant == "" || whiteVariant == ""
        return 0
    uniqueSuffix := DllCall("kernel32\GetCurrentProcessId", "UInt") "-"
        . A_TickCount "-" Random(100000, 999999)
    blackPath := A_Temp "\watchdog-svg-black-" uniqueSuffix ".svg"
    whitePath := A_Temp "\watchdog-svg-white-" uniqueSuffix ".svg"
    try {
        FileAppend(blackVariant, blackPath, "UTF-8-RAW")
        FileAppend(whiteVariant, whitePath, "UTF-8-RAW")
        preferredSize := Max(128, Min(256, iconSize * 4))
        blackSnapshot := GetShellThumbnailPixelSnapshot(blackPath,
            preferredSize)
        whiteSnapshot := GetShellThumbnailPixelSnapshot(whitePath,
            preferredSize)
        recoveredSnapshot := RecoverSvgPixelsFromBackdrops(blackSnapshot,
            whiteSnapshot)
        if !recoveredSnapshot
            return 0
        return CreatePixelSnapshotPaddedIcon(recoveredSnapshot, iconSize,
            cellSize, GetSvgIntrinsicAspectRatio(filePath), offsetX, offsetY)
    } finally {
        try FileDelete(blackPath)
        try FileDelete(whitePath)
    }
}

CreateSvgPaddedIcon(filePath, iconSize, cellSize, useStatusQuality := false,
    offsetX := "", offsetY := "", tintColor := "") {
    ; 状态图标使用更高的超采样倍率后再由 WIC Fant 缩小，可显著改善
    ; 小尺寸圆弧和斜边；普通自定义 SVG 保持原开销，避免大量导入时变慢。
    renderSize := useStatusQuality
        ? Max(256, Min(512, iconSize * 8))
        : Max(128, Min(256, iconSize * 4))
    snapshot := App.svgRenderer.RenderFile(filePath,
        App.iconResources.MainDpi, renderSize)
    if snapshot {
        if tintColor != "" {
            tintedSnapshot := TintButtonIconSnapshot(snapshot, tintColor)
            if tintedSnapshot
                snapshot := tintedSnapshot
        }
        renderedIcon := CreatePixelSnapshotPaddedIcon(snapshot,
            iconSize, cellSize, 0, offsetX, offsetY)
        if renderedIcon
            return renderedIcon
    }
    ; DLL 缺失、加载失败或 SVG 无法解析时，仍允许系统缩略图处理器
    ; 提供后备结果；该路径不会启动浏览器或写入中间 PNG。
    return CreateShellSvgPaddedIcon(filePath, iconSize, cellSize,
        offsetX, offsetY)
}

CreateAnimatedCursorPaddedIcon(filePath, iconSize, cellSize) {
    cursorHandle := 0
    paddedIcon := 0
    try {
        sourceSize := SelectClosestIconSourceSize(iconSize)
        cursorHandle := DllCall("user32\LoadImageW", "Ptr", 0,
            "WStr", filePath, "UInt", Win32.IMAGE_CURSOR,
            "Int", sourceSize, "Int", sourceSize,
            "UInt", Win32.LR_LOADFROMFILE, "Ptr")
        if !cursorHandle
            cursorHandle := DllCall("user32\LoadCursorFromFileW",
                "WStr", filePath, "Ptr")
        if !cursorHandle
            return 0
        paddedIcon := CreateHighQualityPaddedIcon(cursorHandle,
            iconSize, cellSize)
        if !paddedIcon
            paddedIcon := CreateMaskPaddedIcon(cursorHandle,
                iconSize, cellSize)
        return paddedIcon
    } finally {
        if cursorHandle
            try DllCall("user32\DestroyCursor", "Ptr", cursorHandle)
    }
}

CreateCustomImagePaddedIcon(filePath, iconSize, cellSize) {
    filePath := ParseCustomIconSource(filePath).Path
    extension := GetCustomIconSourceExtension(filePath)
    if extension == "ani"
        return CreateAnimatedCursorPaddedIcon(filePath, iconSize, cellSize)
    if extension == "svg"
        return CreateSvgPaddedIcon(filePath, iconSize, cellSize)
    if IsRasterImageIconExtension(extension) {
        paddedIcon := CreateWicDecodedPaddedIcon(filePath,
            iconSize, cellSize, extension == "bmp")
        if paddedIcon
            return paddedIcon
        ; WebP 等格式依赖系统安装的 WIC 编解码器；Explorer 能生成真实
        ; 缩略图时仍可作为后备，但绝不回退为普通文件类型图标。
        return CreateShellThumbnailPaddedIcon(filePath, iconSize, cellSize)
    }
    return 0
}

ReleaseIconComObject(pointer) {
    if !pointer
        return
    vtable := NumGet(pointer, 0, "Ptr")
    release := NumGet(vtable, 2 * A_PtrSize, "Ptr")
    DllCall(release, "Ptr", pointer, "UInt")
}

ShutdownIconResampler(*) {
    factory := App.iconResources.TakeResamplerFactory()
    if !factory
        return
    try ReleaseIconComObject(factory)
}

CreateIconMaskFromAlpha(screenDC, colorBits, width, height) {
    maskStride := Floor((width + 31) / 32) * 4
    bitmapInfo := Buffer(48, 0)
    NumPut("UInt", 40, bitmapInfo, 0)
    NumPut("Int", width, bitmapInfo, 4)
    NumPut("Int", -height, bitmapInfo, 8)
    NumPut("UShort", 1, bitmapInfo, 12)
    NumPut("UShort", 1, bitmapInfo, 14)
    NumPut("UInt", 0x00000000, bitmapInfo, 40)
    NumPut("UInt", 0x00FFFFFF, bitmapInfo, 44)
    maskBits := 0
    maskBitmap := DllCall("gdi32\CreateDIBSection", "Ptr", screenDC,
        "Ptr", bitmapInfo, "UInt", 0, "Ptr*", &maskBits,
        "Ptr", 0, "UInt", 0, "Ptr")
    if !maskBitmap
        return 0
    if !maskBits {
        DllCall("gdi32\DeleteObject", "Ptr", maskBitmap)
        return 0
    }

    Loop maskStride * height
        NumPut("UChar", 0xFF, maskBits, A_Index - 1)
    Loop height {
        y := A_Index - 1
        Loop width {
            x := A_Index - 1
            alpha := NumGet(colorBits, (y * width + x) * 4 + 3, "UChar")
            if alpha > 8 {
                byteOffset := y * maskStride + (x >> 3)
                bitMask := 0x80 >> (x & 7)
                value := NumGet(maskBits, byteOffset, "UChar")
                NumPut("UChar", value & ~bitMask, maskBits, byteOffset)
            }
        }
    }
    return maskBitmap
}

StatusIconResourceFiles() {
    static resourceFiles := Map(
        GuardStatusKind.Initializing, "loader-circle.svg",
        GuardStatusKind.Running, "circle-check-big.svg",
        GuardStatusKind.PermissionMismatch, "shield-alert.svg",
        GuardStatusKind.Paused, "circle-pause.svg",
        GuardStatusKind.SuspectedStop, "triangle-alert-red.svg",
        GuardStatusKind.WaitingObservation, "timer.svg",
        GuardStatusKind.StartCountdown, "timer.svg",
        GuardStatusKind.RetryCountdown, "timer.svg",
        GuardStatusKind.CoolingDown, "timer.svg",
        GuardStatusKind.Starting, "rocket.svg",
        GuardStatusKind.Verifying, "scan-search.svg",
        GuardStatusKind.TargetMissing, "circle-x.svg",
        GuardStatusKind.ProgramMissing, "file-x-2.svg",
        GuardStatusKind.ScriptMissing, "file-code-2.svg",
        GuardStatusKind.RelocationPending, "repeat-2.svg",
        GuardStatusKind.LaunchRetry, "rotate-ccw.svg",
        GuardStatusKind.Unknown, "circle-info-unknown.svg"
    )
    return resourceFiles
}

StatusIconColorRoles() {
    static colorRoles := Map(
        GuardStatusKind.Initializing, "InitializingIcon",
        GuardStatusKind.Running, "SuccessIcon",
        GuardStatusKind.PermissionMismatch, "PermissionIcon",
        GuardStatusKind.Paused, "PauseIcon",
        GuardStatusKind.SuspectedStop, "DangerIcon",
        GuardStatusKind.WaitingObservation, "WaitingIcon",
        GuardStatusKind.StartCountdown, "WaitingIcon",
        GuardStatusKind.RetryCountdown, "WaitingIcon",
        GuardStatusKind.CoolingDown, "WaitingIcon",
        GuardStatusKind.Starting, "StartupIcon",
        GuardStatusKind.Verifying, "QueryIcon",
        GuardStatusKind.TargetMissing, "DangerIcon",
        GuardStatusKind.ProgramMissing, "DangerIcon",
        GuardStatusKind.ScriptMissing, "DangerIcon",
        GuardStatusKind.RelocationPending, "RelocationIcon",
        GuardStatusKind.LaunchRetry, "DangerIcon",
        GuardStatusKind.Unknown, "UnknownIcon"
    )
    return colorRoles
}

GetStatusIconColor(statusKind) {
    colorRoles := StatusIconColorRoles()
    return colorRoles.Has(statusKind)
        ? UiThemeService.Color(colorRoles[statusKind]) : ""
}

GetStatusIconResourcePath(statusKind) {
    resourceFiles := StatusIconResourceFiles()
    if !resourceFiles.Has(statusKind)
        return ""
    resourceName := resourceFiles[statusKind]
    ; A_LineFile 在主脚本被测试入口 Include 时会指向测试脚本，不能作为
    ; 资源根目录。依次覆盖正式运行、子目录入口和 tests\core 入口。
    for relativeRoot in ["", "\..", "\..\.."] {
        candidatePath := A_ScriptDir relativeRoot
            . "\assets\ui-icons\lucide\" resourceName
        if FileExist(candidatePath)
            return candidatePath
    }
    return A_ScriptDir "\assets\ui-icons\lucide\" resourceName
}

CreateStatusResourceIcon(statusKind, glyphSize, cellSize, offsetY := "") {
    resourcePath := GetStatusIconResourcePath(statusKind)
    if resourcePath == "" || !FileExist(resourcePath)
        return 0
    ; SVG 文件保留深色主题原有语义色；浅色主题只在像素快照层替换为同语义
    ; 的高对比色，不改写资源，也不在运行时计算任何图标几何。
    tintColor := UiThemeService.IsDark()
        ? "" : GetStatusIconColor(statusKind)
    return CreateSvgPaddedIcon(resourcePath, glyphSize, cellSize, true,
        "", offsetY, tintColor)
}

StatusIconVisualScale(statusKind) {
    ; SVG 均使用相同 24×24 Lucide 视口和 2px 描边；只有用户认知中属于
    ; 同一过程的等待、文件就绪和查询状态共享图形，其余状态保持独立语义。
    return 1.00
}

GetMainStatusIconVerticalOffset(iconResources) {
    try {
        textCenterDelta := TextVisualAlignment.MeasureFontInkCenterDelta(
            LocalizationService.GetUiFontName(),
            12 * UiScaleService.GetFactor(), 400,
            iconResources.MainDpi,
            Trim(StrReplace(Tr("✅ 运行中"), "✅", "")))
        return Round(textCenterDelta)
    } catch {
        ; 字体度量是视觉增强，不得阻断主图像列表创建。
        return 0
    }
}

AddMainStatusIcons(imageList, statusIconIndices) {
    statusIconIndices.Clear()
    iconResources := App.iconResources
    glyphSize := Max(16, Round(20 * iconResources.MainDpi / 96))
    centerY := Floor((iconResources.MainIconCellPixelSize - glyphSize) / 2)
    verticalOffset := GetMainStatusIconVerticalOffset(iconResources)
    ; ListView 原生文字仍按字体行框布局。把状态 SVG 在透明图标槽内移动到
    ; 可见字形的中心，可在不接管选择、截断和键盘语义的前提下保持图文同轴。
    statusIconY := Max(0, Min(
        iconResources.MainIconCellPixelSize - glyphSize,
        centerY + verticalOffset))
    iconIndexByResource := Map()
    iconIndexByResource.CaseSense := "Off"
    colorRoles := StatusIconColorRoles()
    for statusKind, resourceFile in StatusIconResourceFiles() {
        resourceSlotKey := resourceFile "|"
            . (colorRoles.Has(statusKind) ? colorRoles[statusKind] : "")
        if iconIndexByResource.Has(resourceSlotKey) {
            statusIconIndices[statusKind] :=
                iconIndexByResource[resourceSlotKey]
            continue
        }
        visualSize := Min(iconResources.MainIconCellPixelSize - 2,
            Round(glyphSize * StatusIconVisualScale(statusKind)))
        visualCenterY := Floor(
            (iconResources.MainIconCellPixelSize - visualSize) / 2)
        visualOffsetY := Max(0, Min(
            iconResources.MainIconCellPixelSize - visualSize,
            visualCenterY + (statusIconY - centerY)))
        statusIcon := CreateStatusResourceIcon(statusKind, visualSize,
            iconResources.MainIconCellPixelSize, visualOffsetY)
        if !statusIcon
            statusIcon := CreateStatusResourceIcon(statusKind, visualSize,
                iconResources.MainIconCellPixelSize)
        try iconIndex := statusIcon
                ? IL_Add(imageList, "HICON:" statusIcon)
                : 0
        finally {
            if statusIcon
                try DllCall("user32\DestroyIcon", "Ptr", statusIcon)
        }
        statusIconIndices[statusKind] := iconIndex
        iconIndexByResource[resourceSlotKey] := iconIndex
    }
}

RefreshMainStatusIconAlignment() {
    if !Main.HasOwnProp("appIcons") || !Main.appIcons
        || !Main.HasOwnProp("statusIconIndices")
        || !IsObject(Main.statusIconIndices)
        return false
    imageList := AcquireMainImageListUse(Main.appIcons)
    if !imageList
        return false
    iconResources := App.iconResources
    glyphSize := Max(16, Round(20 * iconResources.MainDpi / 96))
    centerY := Floor((iconResources.MainIconCellPixelSize - glyphSize) / 2)
    verticalOffset := GetMainStatusIconVerticalOffset(iconResources)
    statusIconY := Max(0, Min(
        iconResources.MainIconCellPixelSize - glyphSize,
        centerY + verticalOffset))
    replacedIndices := Map()
    succeeded := true
    redrawSuspended := false
    try {
        if Main.HasOwnProp("lv") && Main.lv {
            Main.lv.Opt("-Redraw")
            redrawSuspended := true
        }
        for statusKind, resourceFile in StatusIconResourceFiles() {
            if !Main.statusIconIndices.Has(statusKind)
                continue
            iconIndex := Main.statusIconIndices[statusKind]
            if iconIndex <= 0 || replacedIndices.Has(iconIndex)
                continue
            visualSize := Min(iconResources.MainIconCellPixelSize - 2,
                Round(glyphSize * StatusIconVisualScale(statusKind)))
            visualCenterY := Floor(
                (iconResources.MainIconCellPixelSize - visualSize) / 2)
            visualOffsetY := Max(0, Min(
                iconResources.MainIconCellPixelSize - visualSize,
                visualCenterY + (statusIconY - centerY)))
            statusIcon := CreateStatusResourceIcon(statusKind, visualSize,
                iconResources.MainIconCellPixelSize, visualOffsetY)
            if !statusIcon {
                succeeded := false
                continue
            }
            try {
                replacedIndex := DllCall("comctl32\ImageList_ReplaceIcon",
                    "Ptr", imageList, "Int", iconIndex - 1,
                    "Ptr", statusIcon, "Int")
                if replacedIndex != iconIndex - 1
                    succeeded := false
                else
                    replacedIndices[iconIndex] := true
            } finally DllCall("user32\DestroyIcon", "Ptr", statusIcon)
        }
        if Main.HasOwnProp("lv") && Main.lv {
            attachedImageList := SendMessage(Win32.LVM_GETIMAGELIST,
                1, 0, Main.lv.Hwnd)
            if attachedImageList != imageList {
                Main.lv.SetImageList(imageList, 1)
                Main.lv.IL := imageList
            }
        }
        if succeeded
            Main.statusIconTheme := UiThemeService.IsDark()
                ? "dark" : "light"
        return succeeded
    } finally {
        if redrawSuspended
            Main.lv.Opt("+Redraw")
        ReleaseMainImageListUse(imageList)
    }
}

AddMainAdminOverlayIcon(imageList) {
    if !imageList
        return false
    iconResources := App.iconResources
    badgeSize := Max(12, Round(14 * iconResources.MainDpi / 96))
    badgeMargin := Max(1, Round(iconResources.MainDpi / 96))
    cellSize := iconResources.MainIconCellPixelSize
    badgeOffset := cellSize - badgeSize - badgeMargin
    sourceIcon := GetWindowsStockIcon(Win32.SIID_SHIELD, Win32.SHIL_JUMBO)
    if !sourceIcon
        sourceIcon := GetWindowsStockIcon(Win32.SIID_SHIELD,
            Win32.SHIL_EXTRALARGE)
    if !sourceIcon
        sourceIcon := GetWindowsStockIconHandle(Win32.SIID_SHIELD)
    if !sourceIcon
        return false
    badgeIcon := 0
    try {
        badgeIcon := CreateHighQualityPaddedIcon(sourceIcon, badgeSize,
            cellSize, badgeOffset, badgeOffset)
        if !badgeIcon
            badgeIcon := CreateMaskPaddedIcon(sourceIcon, badgeSize,
                cellSize, badgeOffset, badgeOffset)
    } finally {
        DllCall("user32\DestroyIcon", "Ptr", sourceIcon)
    }
    if !badgeIcon
        return false
    try badgeIndex := IL_Add(imageList, "HICON:" badgeIcon)
    finally DllCall("user32\DestroyIcon", "Ptr", badgeIcon)
    if !badgeIndex
        return false
    ; 图像列表索引从 0 开始，AHK 的 IL_Add 返回值从 1 开始。overlay 槽 1
    ; 由每一行的 LVIS_OVERLAYMASK 独立启停，不会污染普通守护对象图标。
    return DllCall("comctl32\ImageList_SetOverlayImage", "Ptr", imageList,
        "Int", badgeIndex - 1, "Int", 1, "Int") != 0
}

CreateHighQualityPaddedIcon(hIcon, iconSize, cellSize, offsetX := "",
    offsetY := "") {
    if !hIcon || !EnsureIconResampler()
        return 0
    resamplerFactory := App.iconResources.GetResamplerFactory()
    if !resamplerFactory
        return 0

    iconInfo := Buffer(A_PtrSize == 8 ? 32 : 20, 0)
    if !DllCall("user32\GetIconInfo", "Ptr", hIcon, "Ptr", iconInfo)
        return 0
    bitmapOffset := A_PtrSize == 8 ? 16 : 12
    sourceMaskBitmap := NumGet(iconInfo, bitmapOffset, "Ptr")
    sourceColorBitmap := NumGet(iconInfo, bitmapOffset + A_PtrSize, "Ptr")
    screenDC := DllCall("user32\GetDC", "Ptr", 0, "Ptr")
    wicSource := 0
    wicScaler := 0
    targetColorBitmap := 0
    targetMaskBitmap := 0
    try {
        if !sourceColorBitmap || !screenDC
            return 0
        bitmapObject := Buffer(A_PtrSize == 8 ? 32 : 24, 0)
        if !DllCall("gdi32\GetObjectW", "Ptr", sourceColorBitmap,
            "Int", bitmapObject.Size, "Ptr", bitmapObject)
            return 0
        sourceWidth := NumGet(bitmapObject, 4, "Int")
        sourceHeight := Abs(NumGet(bitmapObject, 8, "Int"))
        if sourceWidth <= 0 || sourceHeight <= 0
            return 0

        sourceInfo := Buffer(40, 0)
        NumPut("UInt", 40, sourceInfo, 0)
        NumPut("Int", sourceWidth, sourceInfo, 4)
        NumPut("Int", -sourceHeight, sourceInfo, 8)
        NumPut("UShort", 1, sourceInfo, 12)
        NumPut("UShort", 32, sourceInfo, 14)
        sourcePixels := Buffer(sourceWidth * sourceHeight * 4, 0)
        if !DllCall("gdi32\GetDIBits", "Ptr", screenDC,
            "Ptr", sourceColorBitmap, "UInt", 0, "UInt", sourceHeight,
            "Ptr", sourcePixels, "Ptr", sourceInfo, "UInt", 0)
            return 0
        hasAlphaChannel := false
        Loop sourceWidth * sourceHeight {
            if NumGet(sourcePixels, (A_Index - 1) * 4 + 3, "UChar") {
                hasAlphaChannel := true
                break
            }
        }
        ; 旧式图标只用 AND mask，没有有效 Alpha；交给 mask 路径，避免透明或黑底。
        if !hasAlphaChannel
            return 0
        sourcePixelFormat := Buffer(16, 0)
        if DllCall("ole32\CLSIDFromString",
            "WStr", "{6FDDC324-4E03-4BFE-B185-3D77768DC910}",
            "Ptr", sourcePixelFormat, "Int") < 0
            return 0
        factoryVtable := NumGet(resamplerFactory, 0, "Ptr")
        createFromMemory := NumGet(factoryVtable, 20 * A_PtrSize, "Ptr")
        if DllCall(createFromMemory, "Ptr", resamplerFactory,
            "UInt", sourceWidth, "UInt", sourceHeight, "Ptr", sourcePixelFormat,
            "UInt", sourceWidth * 4, "UInt", sourcePixels.Size,
            "Ptr", sourcePixels, "Ptr*", &wicSource, "Int") < 0
            return 0
        createScaler := NumGet(factoryVtable, 11 * A_PtrSize, "Ptr")
        if DllCall(createScaler, "Ptr", resamplerFactory,
            "Ptr*", &wicScaler, "Int") < 0 || !wicScaler
            return 0
        scalerVtable := NumGet(wicScaler, 0, "Ptr")
        initializeScaler := NumGet(scalerVtable, 8 * A_PtrSize, "Ptr")
        scaledWidth := iconSize
        scaledHeight := iconSize
        interpolationMode := (scaledWidth < sourceWidth
            || scaledHeight < sourceHeight) ? 3 : 2
        if DllCall(initializeScaler, "Ptr", wicScaler, "Ptr", wicSource,
            "UInt", scaledWidth, "UInt", scaledHeight,
            "Int", interpolationMode, "Int") < 0
            return 0
        scaledPixels := Buffer(scaledWidth * scaledHeight * 4, 0)
        copyPixels := NumGet(scalerVtable, 7 * A_PtrSize, "Ptr")
        if DllCall(copyPixels, "Ptr", wicScaler, "Ptr", 0,
            "UInt", scaledWidth * 4, "UInt", scaledPixels.Size,
            "Ptr", scaledPixels, "Int") < 0
            return 0

        targetInfo := Buffer(40, 0)
        NumPut("UInt", 40, targetInfo, 0)
        NumPut("Int", cellSize, targetInfo, 4)
        NumPut("Int", -cellSize, targetInfo, 8)
        NumPut("UShort", 1, targetInfo, 12)
        NumPut("UShort", 32, targetInfo, 14)
        targetBits := 0
        targetColorBitmap := DllCall("gdi32\CreateDIBSection", "Ptr", screenDC,
            "Ptr", targetInfo, "UInt", 0, "Ptr*", &targetBits,
            "Ptr", 0, "UInt", 0, "Ptr")
        if !targetColorBitmap || !targetBits
            return 0
        if offsetX == "" && offsetY == "" {
            offsetX := Floor((cellSize - scaledWidth) / 2)
            offsetY := Floor((cellSize - scaledHeight) / 2)
        } else {
            try {
                offsetX := Integer(offsetX)
                offsetY := Integer(offsetY)
            } catch {
                return 0
            }
            if offsetX < 0 || offsetY < 0
                || offsetX + scaledWidth > cellSize
                || offsetY + scaledHeight > cellSize
                return 0
        }
        Loop scaledHeight {
            row := A_Index - 1
            destination := targetBits
                + ((offsetY + row) * cellSize + offsetX) * 4
            source := scaledPixels.Ptr + row * scaledWidth * 4
            DllCall("ntdll\RtlMoveMemory", "Ptr", destination,
                "Ptr", source, "UPtr", scaledWidth * 4)
        }
        targetMaskBitmap := CreateIconMaskFromAlpha(screenDC,
            targetBits, cellSize, cellSize)
        if !targetMaskBitmap
            return 0

        outputInfo := Buffer(A_PtrSize == 8 ? 32 : 20, 0)
        NumPut("Int", 1, outputInfo, 0)
        NumPut("Ptr", targetMaskBitmap, outputInfo, bitmapOffset)
        NumPut("Ptr", targetColorBitmap, outputInfo, bitmapOffset + A_PtrSize)
        return DllCall("user32\CreateIconIndirect", "Ptr", outputInfo, "Ptr")
    } finally {
        try ReleaseIconComObject(wicScaler)
        try ReleaseIconComObject(wicSource)
        if targetMaskBitmap
            try DllCall("gdi32\DeleteObject", "Ptr", targetMaskBitmap)
        if targetColorBitmap
            try DllCall("gdi32\DeleteObject", "Ptr", targetColorBitmap)
        if sourceMaskBitmap
            try DllCall("gdi32\DeleteObject", "Ptr", sourceMaskBitmap)
        if sourceColorBitmap
            try DllCall("gdi32\DeleteObject", "Ptr", sourceColorBitmap)
        if screenDC
            try DllCall("user32\ReleaseDC", "Ptr", 0, "Ptr", screenDC)
    }
}

CreateMaskPaddedIcon(hIcon, iconSize, cellSize, offsetX := "",
    offsetY := "") {
    if !hIcon || iconSize <= 0 || cellSize < iconSize
        return 0
    screenDC := DllCall("user32\GetDC", "Ptr", 0, "Ptr")
    colorDC := 0
    maskDC := 0
    colorBitmap := 0
    maskBitmap := 0
    previousColorBitmap := 0
    previousMaskBitmap := 0
    try {
        colorDC := DllCall("gdi32\CreateCompatibleDC", "Ptr", screenDC, "Ptr")
        maskDC := DllCall("gdi32\CreateCompatibleDC", "Ptr", screenDC, "Ptr")
        bitmapInfo := Buffer(40, 0)
        NumPut("UInt", 40, bitmapInfo, 0)
        NumPut("Int", cellSize, bitmapInfo, 4)
        NumPut("Int", -cellSize, bitmapInfo, 8)
        NumPut("UShort", 1, bitmapInfo, 12)
        NumPut("UShort", 32, bitmapInfo, 14)
        bits := 0
        colorBitmap := DllCall("gdi32\CreateDIBSection", "Ptr", screenDC,
            "Ptr", bitmapInfo, "UInt", 0, "Ptr*", &bits,
            "Ptr", 0, "UInt", 0, "Ptr")
        maskBitmap := DllCall("gdi32\CreateBitmap", "Int", cellSize,
            "Int", cellSize, "UInt", 1, "UInt", 1, "Ptr", 0, "Ptr")
        if !colorDC || !maskDC || !colorBitmap || !maskBitmap || !bits
            return 0
        previousColorBitmap := DllCall("gdi32\SelectObject", "Ptr", colorDC,
            "Ptr", colorBitmap, "Ptr")
        previousMaskBitmap := DllCall("gdi32\SelectObject", "Ptr", maskDC,
            "Ptr", maskBitmap, "Ptr")
        DllCall("ntdll\RtlZeroMemory", "Ptr", bits,
            "UPtr", cellSize * cellSize * 4)
        DllCall("gdi32\PatBlt", "Ptr", maskDC, "Int", 0, "Int", 0,
            "Int", cellSize, "Int", cellSize, "UInt", 0x00FF0062)
        if offsetX == "" && offsetY == "" {
            offsetX := Floor((cellSize - iconSize) / 2)
            offsetY := Floor((cellSize - iconSize) / 2)
        } else {
            try {
                offsetX := Integer(offsetX)
                offsetY := Integer(offsetY)
            } catch {
                return 0
            }
            if offsetX < 0 || offsetY < 0
                || offsetX + iconSize > cellSize
                || offsetY + iconSize > cellSize
                return 0
        }
        DllCall("user32\DrawIconEx", "Ptr", colorDC, "Int", offsetX,
            "Int", offsetY, "Ptr", hIcon, "Int", iconSize, "Int", iconSize,
            "UInt", 0, "Ptr", 0, "UInt", 0x0003)
        DllCall("user32\DrawIconEx", "Ptr", maskDC, "Int", offsetX,
            "Int", offsetY, "Ptr", hIcon, "Int", iconSize, "Int", iconSize,
            "UInt", 0, "Ptr", 0, "UInt", 0x0001)
        iconInfo := Buffer(A_PtrSize == 8 ? 32 : 20, 0)
        NumPut("Int", 1, iconInfo, 0)
        bitmapOffset := A_PtrSize == 8 ? 16 : 12
        NumPut("Ptr", maskBitmap, iconInfo, bitmapOffset)
        NumPut("Ptr", colorBitmap, iconInfo, bitmapOffset + A_PtrSize)
        return DllCall("user32\CreateIconIndirect", "Ptr", iconInfo, "Ptr")
    } finally {
        if previousColorBitmap && previousColorBitmap != -1
            try DllCall("gdi32\SelectObject", "Ptr", colorDC,
                "Ptr", previousColorBitmap)
        if previousMaskBitmap && previousMaskBitmap != -1
            try DllCall("gdi32\SelectObject", "Ptr", maskDC,
                "Ptr", previousMaskBitmap)
        if colorBitmap
            try DllCall("gdi32\DeleteObject", "Ptr", colorBitmap)
        if maskBitmap
            try DllCall("gdi32\DeleteObject", "Ptr", maskBitmap)
        if colorDC
            try DllCall("gdi32\DeleteDC", "Ptr", colorDC)
        if maskDC
            try DllCall("gdi32\DeleteDC", "Ptr", maskDC)
        if screenDC
            try DllCall("user32\ReleaseDC", "Ptr", 0, "Ptr", screenDC)
    }
}

AddIconToImageList(imageList, hIcon, useHighQualityResampling := false) {
    if !hIcon
        return 0
    paddedIcon := 0
    if imageList == Main.appIcons {
        iconResources := App.iconResources
        if useHighQualityResampling
            try paddedIcon := CreateHighQualityPaddedIcon(hIcon,
                iconResources.MainIconPixelSize,
                iconResources.MainIconCellPixelSize)
        if !paddedIcon
            paddedIcon := CreateMaskPaddedIcon(hIcon,
                iconResources.MainIconPixelSize,
                iconResources.MainIconCellPixelSize)
    }
    iconToAdd := paddedIcon ? paddedIcon : hIcon
    try return IL_Add(imageList, "HICON:" iconToAdd)
    finally {
        if paddedIcon
            try DllCall("user32\DestroyIcon", "Ptr", paddedIcon)
    }
}

FormatMainListLabel(name, isAdmin := false) {
    ; 管理员状态由应用图标右下角的 Windows 库存 overlay 表示，不再把 Emoji 拼进
    ; 可编辑名称。NBSP 仅负责稳定保留应用图标与名称之间的少量间距。
    return Chr(0x00A0) name
}

GetDefaultMainDisplayName(path) {
    SplitPath(path, , , , &nameNoExt)
    return nameNoExt != "" ? nameNoExt : path
}

GetMainDisplayName(path, stateObj := "") {
    if stateObj && stateObj.HasOwnProp("DisplayConfig") {
        displayName := Trim(stateObj.DisplayConfig.Name)
        if (displayName != "")
            return displayName
    }
    return GetDefaultMainDisplayName(path)
}

GetMainDisplayIconSource(path, stateObj := "") {
    if stateObj && stateObj.HasOwnProp("DisplayConfig") {
        iconPath := stateObj.DisplayConfig.IconPath
        if (iconPath != "" && CustomIconSourceExists(iconPath))
            return iconPath
    }
    return path
}

AcquireMainImageListUse(imageList) {
    return App.iconResources.AcquireImageList(imageList,
        Main.appIcons)
}

ReleaseMainImageListUse(imageList) {
    if App.iconResources.ReleaseImageList(imageList) {
        ClearImageListIconCache(imageList)
        try IL_Destroy(imageList)
    }
}

RetireMainImageList(imageList) {
    if App.iconResources.RetireImageList(imageList, Main.appIcons) {
        ClearImageListIconCache(imageList)
        try IL_Destroy(imageList)
    }
}

IsMainImageListTracked(imageList) {
    return App.iconResources.IsImageListTracked(imageList,
        Main.appIcons)
}

GetMainListIconIndex(path, stateObj, imageList) {
    imageList := AcquireMainImageListUse(imageList)
    if !imageList
        return 0
    try return GetFileIconIndex(GetMainDisplayIconSource(path, stateObj),
        imageList)
    finally ReleaseMainImageListUse(imageList)
}

ScheduleMainListNativeSurfaceRefresh(delayMs := 15) {
    if !Main.HasOwnProp("listSelectionPresenter")
        || !IsObject(Main.listSelectionPresenter)
        return false
    return Main.listSelectionPresenter.ScheduleNativeSurfaceRefresh(delayMs)
}

SetMainListAdminOverlay(row, isAdmin) {
    if !Main.lv || row < 1 || row > Main.lv.GetCount()
        return false
    item := Buffer(A_PtrSize == 8 ? 88 : 60, 0)
    NumPut("UInt", Win32.LVIF_STATE, item, 0)
    NumPut("Int", row - 1, item, 4)
    NumPut("UInt", isAdmin ? (1 << 8) : 0, item, 12)
    NumPut("UInt", Win32.LVIS_OVERLAYMASK, item, 16)
    updated := SendMessage(Win32.LVM_SETITEMW, 0, item.Ptr,
        Main.lv.Hwnd) != 0
    if updated
        ScheduleMainListNativeSurfaceRefresh()
    return updated
}

RefreshMainListDisplay(path) {
    if !App.appStates.Has(path)
        return false
    row := FindRow(path)
    if !row
        return false
    stateObj := App.appStates[path]
    Main.lv.Modify(row, "Col1", FormatMainListLabel(
        GetMainDisplayName(path, stateObj), stateObj.RunAsAdmin))
    SetMainListAdminOverlay(row, stateObj.RunAsAdmin)
    iconIndex := GetMainListIconIndex(path, stateObj, Main.lv.IL)
    if iconIndex
        Main.lv.Modify(row, "Icon" iconIndex)
    ScheduleMainListTemporarySortRefresh(1)
    return true
}

NormalizeUserVisibleParentheses(text) {
    ; 中文界面不保留“空格 + 半角括号”的英文排版痕迹。
    text := String(text)
    return LocalizationService.IsChinese()
        ? RegExReplace(text, "\h+\(([^()\r\n]*)\)", "（$1）")
        : text
}

FormatMainStatusLabel(statusText) {
    ; 原生 ListView 会把 Emoji 回退为单色字形，状态色改由真彩图标槽呈现。
    label := RegExReplace(statusText,
        "^(?:✅|❌|⚠|⏸|⏳|🔄|🚀)\x{FE0F}?\h*", "")
    return NormalizeUserVisibleParentheses(label)
}

GetMainStatusVisualKind(stateObj) {
    if !IsObject(stateObj)
        return GuardStatusKind.Unknown
    if !stateObj.Enabled || stateObj.Phase == GuardPhase.Paused
        return GuardStatusKind.Paused
    if stateObj.MissingSinceTicks
        && stateObj.StatusKind != GuardStatusKind.ProgramMissing
        && stateObj.StatusKind != GuardStatusKind.ScriptMissing
        return GuardStatusKind.TargetMissing
    if stateObj.RunAsAdmin && stateObj.PIDElevationChecked
        && stateObj.PIDElevationState == 0
        return GuardStatusKind.PermissionMismatch
    resourceFiles := StatusIconResourceFiles()
    if stateObj.StatusKind != "" && resourceFiles.Has(stateObj.StatusKind)
        return stateObj.StatusKind
    ; 兼容仅构造核心控制器、尚未发布首条展示状态的极早阶段。正式更新
    ; 都会显式携带 StatusKind，因此这里不会把不同用户状态重新合并。
    switch stateObj.Phase {
        case GuardPhase.Running:
            return GuardStatusKind.Running
        case GuardPhase.SuspectedStopped:
            return GuardStatusKind.SuspectedStop
        case GuardPhase.WaitingRestart:
            return stateObj.FailCount > 0
                ? GuardStatusKind.RetryCountdown
                : GuardStatusKind.StartCountdown
        case GuardPhase.CoolingDown:
            return GuardStatusKind.CoolingDown
        case GuardPhase.Starting:
            return GuardStatusKind.Starting
        case GuardPhase.Verifying:
            return GuardStatusKind.Verifying
        case GuardPhase.Initializing:
            return GuardStatusKind.Initializing
        case GuardPhase.Exhausted:
            return GuardStatusKind.TargetMissing
        default:
            return GuardStatusKind.Unknown
    }
}

GetMainStatusSemanticPriority(statusKind) {
    ; 数值越小越靠前。具体异常先于未知异常，恢复与等待过程居中，暂停和
    ; 正常运行置后；排序完全依赖稳定语义键，不受界面语言或状态文案影响。
    static priorities := Map(
        GuardStatusKind.PermissionMismatch, 2,
        GuardStatusKind.TargetMissing, 3,
        GuardStatusKind.ProgramMissing, 4,
        GuardStatusKind.ScriptMissing, 5,
        GuardStatusKind.RelocationPending, 6,
        GuardStatusKind.SuspectedStop, 7,
        GuardStatusKind.LaunchRetry, 8,
        GuardStatusKind.CoolingDown, 9,
        GuardStatusKind.RetryCountdown, 10,
        GuardStatusKind.Unknown, 11,
        GuardStatusKind.WaitingObservation, 30,
        GuardStatusKind.StartCountdown, 31,
        GuardStatusKind.Starting, 32,
        GuardStatusKind.Verifying, 33,
        GuardStatusKind.Initializing, 34,
        GuardStatusKind.Paused, 40,
        GuardStatusKind.Running, 50)
    return priorities.Has(statusKind)
        ? priorities[statusKind] : priorities[GuardStatusKind.Unknown]
}

GetMainStatusSortKey(stateObj, sequence, descending := false) {
    statusKind := GetMainStatusVisualKind(stateObj)
    try sequence := Min(0x7FFFFFFF, Max(0, Integer(sequence)))
    catch
        sequence := 0
    ; SortDesc 会反转整个键，因此降序时先反转序号部分，使同一状态组内
    ; 仍按用户保存的自定义顺序排列。
    stableSequence := descending ? 0x7FFFFFFF - sequence : sequence
    return Format("{:02}|{}",
        GetMainStatusSemanticPriority(statusKind), stableSequence)
}

IsMainStatusSortDescending() {
    return Main.HasOwnProp("listHeader") && IsObject(Main.listHeader)
        && Main.listHeader.HasActiveSort()
        && Main.listHeader.GetSortColumn() == 5
        && Main.listHeader.SortDescending
}

SetMainStatusSortKey(row, stateObj := "", descending := "") {
    if (row < 1 || row > Main.lv.GetCount())
        return false
    if !IsObject(stateObj) {
        try {
            path := NormalizeTargetPath(Main.lv.GetText(row, 3))
            if App.appStates.Has(path)
                stateObj := App.appStates[path]
        }
    }
    if descending == ""
        descending := IsMainStatusSortDescending()
    sequence := Main.lv.GetText(row, 4)
    Main.lv.Modify(row, "Col5", GetMainStatusSortKey(stateObj, sequence,
        descending))
    ScheduleMainListNativeSurfaceRefresh()
    return true
}

RefreshMainStatusSortKeys(descending := "", scheduleSort := true) {
    if !Main.lv
        return 0
    if descending == ""
        descending := IsMainStatusSortDescending()
    refreshed := 0
    Loop Main.lv.GetCount() {
        if SetMainStatusSortKey(A_Index, "", descending)
            refreshed++
    }
    if refreshed && scheduleSort
        ScheduleMainListTemporarySortRefresh(5)
    ScheduleMainListNativeSurfaceRefresh()
    return refreshed
}

SetMainListSubItemIcon(row, iconIndex) {
    if (row < 1 || !Main.lv)
        return false
    listItem := Buffer(A_PtrSize == 8 ? 88 : 60, 0)
    NumPut("UInt", Win32.LVIF_IMAGE, listItem, 0)
    NumPut("Int", row - 1, listItem, 4)
    NumPut("Int", 1, listItem, 8) ; 状态列的零基子项索引
    NumPut("Int", iconIndex > 0 ? iconIndex - 1 : -1,
        listItem, A_PtrSize == 8 ? 36 : 28)
    updated := SendMessage(Win32.LVM_SETITEMW, 0,
        listItem.Ptr, Main.lv.Hwnd) != 0
    if updated
        ScheduleMainListNativeSurfaceRefresh()
    return updated
}

DrawMainListSubItem(listView, notification) {
    subItemOffset := A_PtrSize == 8 ? 88 : 56
    column := NumGet(notification, subItemOffset, "Int") + 1
    if column != MainWindow.SequenceColumn
        return ""
    return DrawMainSequenceSubItem(listView, notification)
}

DrawMainSequenceSubItem(listView, notification) {
    itemSpecOffset := A_PtrSize == 8 ? 56 : 36
    row := NumGet(notification, itemSpecOffset, "UPtr") + 1
    if row < 1 || row > listView.GetCount()
        return Win32.CDRF_SKIPDEFAULT
    cellRect := GetMainListSubItemRect(listView, row,
        MainWindow.SequenceColumn)
    hdcOffset := A_PtrSize == 8 ? 32 : 16
    hdc := NumGet(notification, hdcOffset, "Ptr")
    if !IsObject(cellRect) || !hdc
        return Win32.CDRF_SKIPDEFAULT

    text := listView.GetText(row, MainWindow.SequenceColumn)
    path := listView.GetText(row, 3)
    colorKey := GetMainSequenceColorKey(path)
    if colorKey == ""
        return Win32.CDRF_DODEFAULT
    font := SendMessage(Win32.WM_GETFONT, 0, 0, listView.Hwnd)
    previousFont := font ? DllCall("gdi32\SelectObject", "Ptr", hdc,
        "Ptr", font, "Ptr") : 0
    previousBkMode := DllCall("gdi32\SetBkMode", "Ptr", hdc,
        "Int", 1, "Int")
    previousTextColor := DllCall("gdi32\SetTextColor", "Ptr", hdc,
        "UInt", ColorRefFromHex(UiThemeService.Color("Text")), "UInt")
    try {
        extent := RoundedButtonRenderer.MeasureText(hdc, text)
        dpi := DllCall("user32\GetDpiForWindow", "Ptr", listView.Hwnd,
            "UInt")
        if !dpi
            dpi := 96
        dotSize := Max(4, Round(MainWindow.SequenceDotDiameterDip
            * dpi / 96))
        selectionInset := Max(2, Round(
            ListViewSelectionPresenter.HorizontalInsetDip * dpi / 96))
        cellWidth := cellRect.Right - cellRect.Left
        textLeft := cellRect.Left
            + Max(0, Floor((cellWidth - extent.Width) / 2))
        dotLeft := cellRect.Left + selectionInset
        dotTop := cellRect.Top + Max(0, Floor(
            (cellRect.Bottom - cellRect.Top - dotSize) / 2))
        brush := DllCall("gdi32\CreateSolidBrush", "UInt",
            ColorRefFromHex(MainSequenceColorPalette.Color(colorKey)), "Ptr")
        if brush {
            previousBrush := DllCall("gdi32\SelectObject", "Ptr", hdc,
                "Ptr", brush, "Ptr")
            nullPen := DllCall("gdi32\GetStockObject", "Int", 8, "Ptr")
            previousPen := nullPen ? DllCall("gdi32\SelectObject", "Ptr",
                hdc, "Ptr", nullPen, "Ptr") : 0
            try DllCall("gdi32\Ellipse", "Ptr", hdc,
                "Int", dotLeft, "Int", dotTop,
                "Int", dotLeft + dotSize, "Int", dotTop + dotSize)
            finally {
                if previousPen
                    DllCall("gdi32\SelectObject", "Ptr", hdc, "Ptr",
                        previousPen, "Ptr")
                if previousBrush
                    DllCall("gdi32\SelectObject", "Ptr", hdc, "Ptr",
                        previousBrush, "Ptr")
                DllCall("gdi32\DeleteObject", "Ptr", brush)
            }
        }
        if text != "" {
            textRect := Buffer(16, 0)
            NumPut("Int", textLeft, textRect, 0)
            NumPut("Int", cellRect.Top, textRect, 4)
            NumPut("Int", Min(cellRect.Right,
                textLeft + extent.Width), textRect, 8)
            NumPut("Int", cellRect.Bottom, textRect, 12)
            DllCall("user32\DrawTextW", "Ptr", hdc, "Str", text,
                "Int", StrLen(text), "Ptr", textRect,
                "UInt", 0x00000824, "Int")
        }
    } finally {
        DllCall("gdi32\SetTextColor", "Ptr", hdc,
            "UInt", previousTextColor)
        DllCall("gdi32\SetBkMode", "Ptr", hdc,
            "Int", previousBkMode)
        if previousFont
            DllCall("gdi32\SelectObject", "Ptr", hdc, "Ptr",
                previousFont, "Ptr")
    }
    return Win32.CDRF_SKIPDEFAULT
}

GetMainListSubItemRect(listView, row, column) {
    if !IsObject(listView) || !listView.Hwnd || row < 1 || column < 1
        return ""
    rect := Buffer(16, 0)
    NumPut("Int", 0, rect, 0)
    NumPut("Int", column - 1, rect, 4)
    if !SendMessage(Win32.LVM_GETSUBITEMRECT, row - 1, rect.Ptr, ,
            listView.Hwnd)
        return ""
    return {
        Left: NumGet(rect, 0, "Int"),
        Top: NumGet(rect, 4, "Int"),
        Right: NumGet(rect, 8, "Int"),
        Bottom: NumGet(rect, 12, "Int")
    }
}

GetMainSequenceColorKey(path) {
    path := NormalizeTargetPath(path)
    if path == "" || !App.appStates.Has(path)
        return ""
    stateObj := App.appStates[path]
    if !stateObj.HasOwnProp("DisplayConfig")
        return ""
    display := App.displayConfigCodec.Normalize(stateObj.DisplayConfig)
    ; 空值表示沿用询问守护的默认绿点；none 是用户明确清除，不能再回退。
    if display.SequenceColor == ""
        return stateObj.HasOwnProp("AskBeforeRestart")
            && stateObj.AskBeforeRestart ? "sage" : ""
    return MainSequenceColorPalette.Resolve(display.SequenceColor)
}

SetMainListStatus(row, statusText) {
    if (row < 1 || row > Main.lv.GetCount())
        return
    Main.lv.Modify(row, "Col2", FormatMainStatusLabel(statusText))
    stateObj := ""
    try {
        path := NormalizeTargetPath(Main.lv.GetText(row, 3))
        if App.appStates.Has(path)
            stateObj := App.appStates[path]
    }
    statusKind := GetMainStatusVisualKind(stateObj)
    iconIndex := Main.HasOwnProp("statusIconIndices")
        && Main.statusIconIndices.Has(statusKind)
        ? Main.statusIconIndices[statusKind]
        : 0
    SetMainListSubItemIcon(row, iconIndex)
    SetMainStatusSortKey(row, stateObj)
    ScheduleMainListTemporarySortRefresh(5)
}

ApplyDarkListViewTheme(hLV) {
    ; 通过 SetWindowTheme 和 AllowDarkModeForWindow 将 ListView 及其滚动条
    ; 设定为当前明暗样式；同时显式设置颜色，避免系统主题切换后出现白色闪烁。
    if !DllCall("user32\IsWindow", "Ptr", hLV, "Int")
        return
    dark := UiThemeService.IsDark()
    themeName := UiThemeService.GetListThemeName()
    if (VerCompare(A_OSVersion, "10.0.17763") >= 0) {
        UiThemeService.AllowDarkModeForWindow(hLV, dark)
        try DllCall("uxtheme\SetWindowTheme", "Ptr", hLV, "Str", themeName, "Ptr", 0)
        hHeader := SendMessage(Win32.LVM_GETHEADER, 0, 0, hLV)
        if (hHeader) {
            UiThemeService.AllowDarkModeForWindow(hHeader, dark)
            try DllCall("uxtheme\SetWindowTheme", "Ptr", hHeader, "Str",
                dark ? "DarkMode_ItemsView" : "Explorer", "Ptr", 0)
            try DllCall("user32\InvalidateRect", "Ptr", hHeader, "Ptr", 0, "Int", 1)
        }
    }
    ; ListView 的 COLORREF 按 BGR 传递；AHK 颜色字符串是 RGB。
    SendMessage(0x1001, 0, ColorRefFromHex(UiThemeService.Color("Surface")),,
        hLV)
    SendMessage(0x1024, 0, ColorRefFromHex(UiThemeService.Color("Text")),,
        hLV)
    SendMessage(0x1026, 0,
        ColorRefFromHex(UiThemeService.Color("Surface")),, hLV)
    try DllCall("user32\InvalidateRect", "Ptr", hLV, "Ptr", 0, "Int", 1)
}

ApplyDarkControlTheme(hCtrl, themeName := "", redrawNow := true) {
    if !hCtrl || !DllCall("user32\IsWindow", "Ptr", hCtrl, "Int")
        return false
    if (VerCompare(A_OSVersion, "10.0.17763") < 0)
        return false
    dark := UiThemeService.IsDark()
    themeName := InStr(themeName, "CFD", false)
        ? UiThemeService.GetComboThemeName()
        : UiThemeService.GetExplorerThemeName()

    UiThemeService.AllowDarkModeForWindow(hCtrl, dark)
    themeApplied := false
    try themeApplied := DllCall("uxtheme\SetWindowTheme", "Ptr", hCtrl,
        "Str", themeName, "Ptr", 0, "Int") == 0
    ; 窗口已可见时一次性重绘控件树以更新边框和滚动条；遮蔽或隐藏构建期交由首次揭示统一绘制。
    if redrawNow && DllCall("user32\IsWindowVisible", "Ptr", hCtrl, "Int")
        try DllCall("user32\RedrawWindow", "Ptr", hCtrl, "Ptr", 0,
            "Ptr", 0, "UInt", 0x485, "Int")
    return themeApplied
}

ColorRefFromHex(color) {
    value := ParseButtonColorValue(color)
    if value < 0
        return 0
    return ((value & 0xFF) << 16) | (value & 0xFF00) | ((value >> 16) & 0xFF)
}

GetComboBoxThemeHandles(hCombo) {
    handles := {Combo: hCombo, Item: 0, List: 0}
    if !hCombo || !DllCall("user32\IsWindow", "Ptr", hCombo, "Int")
        return handles

    ; COMBOBOXINFO 的三个 HWND 从偏移 40 开始，x64 会自然按 8 字节对齐。
    comboInfo := Buffer(40 + 3 * A_PtrSize, 0)
    NumPut("UInt", comboInfo.Size, comboInfo, 0)
    if !DllCall("user32\GetComboBoxInfo", "Ptr", hCombo,
            "Ptr", comboInfo, "Int")
        return handles
    comboHandle := NumGet(comboInfo, 40, "Ptr")
    handles.Combo := comboHandle ? comboHandle : hCombo
    handles.Item := NumGet(comboInfo, 40 + A_PtrSize, "Ptr")
    handles.List := NumGet(comboInfo, 40 + 2 * A_PtrSize, "Ptr")
    return handles
}

GetComboBoxDisplayPadding() {
    ; 原生 DropDownList 没有水平内边距消息。显示标签两端使用一个 en space，
    ; 既能在收起区和弹出列表中形成稳定留白，也不会改动按索引保存的真实配置值。
    static padding := Chr(0x2002)
    return padding
}

AddComboBoxDisplayPadding(items) {
    paddedItems := []
    padding := GetComboBoxDisplayPadding()
    for item in items
        paddedItems.Push(padding String(item) padding)
    return paddedItems
}

class DarkComboBoxListThemeRegistry {
    static ListHandles := Map()
    static SubclassedLists := Map()
    static ComboHandles := Map()
    static ComboStates := Map()
    static MessageRegistered := false
    static ComboSubclassId := 0x44434258 ; 下拉框子类标识 "DCBX"
    static ListSubclassId := 0x4443424C  ; 弹出列表子类标识 "DCBL"
    static ComboCallbackPtr := 0
    static ListCallbackPtr := 0
    static BackgroundColorRef := 0x262525
    static TextColorRef := 0xFFFFFF

    static EnsureCallbacks() {
        if !this.ComboCallbackPtr {
            try this.ComboCallbackPtr := CallbackCreate(
                DarkComboBoxControlSubclassProc, "", 6)
            catch
                this.ComboCallbackPtr := 0
        }
        if !this.ListCallbackPtr {
            try this.ListCallbackPtr := CallbackCreate(
                DarkComboBoxListSubclassProc, "", 6)
            catch
                this.ListCallbackPtr := 0
        }
        return this.ComboCallbackPtr != 0 && this.ListCallbackPtr != 0
    }

    static RegisterCombo(hCombo) {
        if !hCombo || !DllCall("user32\IsWindow", "Ptr", hCombo, "Int")
            return false
        this.PruneDestroyedCombos()
        this.ComboHandles[hCombo] := true
        if !this.ComboStates.Has(hCombo) {
            subclassed := false
            if this.EnsureCallbacks() {
                subclassed := DllCall("comctl32\SetWindowSubclass",
                    "Ptr", hCombo, "Ptr", this.ComboCallbackPtr,
                    "UPtr", this.ComboSubclassId, "UPtr", 0, "Int") != 0
            }
            this.ComboStates[hCombo] := {
                Hot: false,
                Dropped: false,
                Subclassed: subclassed
            }
        }
        return true
    }

    static UnregisterCombo(hCombo) {
        if !hCombo
            return
        if this.ComboHandles.Has(hCombo)
            this.ComboHandles.Delete(hCombo)
        if this.ComboStates.Has(hCombo) {
            state := this.ComboStates[hCombo]
            this.ComboStates.Delete(hCombo)
            if state.Subclassed && this.ComboCallbackPtr
                && DllCall("user32\IsWindow", "Ptr", hCombo, "Int") {
                DllCall("comctl32\RemoveWindowSubclass", "Ptr", hCombo,
                    "Ptr", this.ComboCallbackPtr,
                    "UPtr", this.ComboSubclassId, "Int")
            }
        }
    }

    static HandleComboDestroyed(hCombo) {
        if this.ComboHandles.Has(hCombo)
            this.ComboHandles.Delete(hCombo)
        if this.ComboStates.Has(hCombo)
            this.ComboStates.Delete(hCombo)
        if hCombo && this.ComboCallbackPtr
            && DllCall("user32\IsWindow", "Ptr", hCombo, "Int") {
            DllCall("comctl32\RemoveWindowSubclass", "Ptr", hCombo,
                "Ptr", this.ComboCallbackPtr,
                "UPtr", this.ComboSubclassId, "Int")
        }
    }

    static PruneDestroyedCombos() {
        stale := []
        for comboHwnd in this.ComboHandles {
            if !DllCall("user32\IsWindow", "Ptr", comboHwnd, "Int")
                stale.Push(comboHwnd)
        }
        for comboHwnd in stale {
            this.ComboHandles.Delete(comboHwnd)
            if this.ComboStates.Has(comboHwnd)
                this.ComboStates.Delete(comboHwnd)
        }
    }

    static Register(hList, hCombo) {
        if !hList || !hCombo
            || !DllCall("user32\IsWindow", "Ptr", hList, "Int")
            || !DllCall("user32\IsWindow", "Ptr", hCombo, "Int")
            return false
        this.RegisterCombo(hCombo)
        this.ListHandles[hList] := hCombo
        if !this.SubclassedLists.Has(hList) && this.EnsureCallbacks() {
            if DllCall("comctl32\SetWindowSubclass", "Ptr", hList,
                    "Ptr", this.ListCallbackPtr,
                    "UPtr", this.ListSubclassId, "UPtr", 0, "Int") {
                this.SubclassedLists[hList] := true
            }
        }
        if !this.MessageRegistered {
            OnMessage(0x0134, ObjBindMethod(this, "HandleListColor"))
            this.MessageRegistered := true
        }
        return true
    }

    static Unregister(hList) {
        if !hList
            return
        if this.ListHandles.Has(hList)
            this.ListHandles.Delete(hList)
        if this.SubclassedLists.Has(hList) {
            this.SubclassedLists.Delete(hList)
            if this.ListCallbackPtr
                && DllCall("user32\IsWindow", "Ptr", hList, "Int") {
                DllCall("comctl32\RemoveWindowSubclass", "Ptr", hList,
                    "Ptr", this.ListCallbackPtr,
                    "UPtr", this.ListSubclassId, "Int")
            }
        }
    }

    static HandleListDestroyed(hList) {
        if this.ListHandles.Has(hList)
            this.ListHandles.Delete(hList)
        if this.SubclassedLists.Has(hList)
            this.SubclassedLists.Delete(hList)
        if hList && this.ListCallbackPtr
            && DllCall("user32\IsWindow", "Ptr", hList, "Int") {
            DllCall("comctl32\RemoveWindowSubclass", "Ptr", hList,
                "Ptr", this.ListCallbackPtr,
                "UPtr", this.ListSubclassId, "Int")
        }
    }

    static IsRegistered(hList) {
        return hList && this.ListHandles.Has(hList)
    }

    static HandleMeasureItem(lParam, parentHwnd := 0) {
        if !lParam || NumGet(lParam, 0, "UInt") != Win32.ODT_COMBOBOX
            return ""
        dpi := parentHwnd && DllCall("user32\IsWindow", "Ptr", parentHwnd, "Int")
            ? DllCall("user32\GetDpiForWindow", "Ptr", parentHwnd, "UInt")
            : 96
        if !dpi
            dpi := 96
        ; 控件创建期尚未设置最终缩放字体，先提供按窗口 DPI 对齐的基准行高，随后由 SyncItemHeights 精确同步。
        NumPut("UInt", Max(18, Round(20 * dpi / 96)), lParam, 16)
        return 1
    }

    static SyncItemHeights(hCombo) {
        if !hCombo || !DllCall("user32\IsWindow", "Ptr", hCombo, "Int")
            return false
        dpi := DllCall("user32\GetDpiForWindow", "Ptr", hCombo, "UInt")
        if !dpi
            dpi := 96
        textHeight := 0
        fontHandle := SendMessage(Win32.WM_GETFONT, 0, 0, hCombo)
        hdc := DllCall("user32\GetDC", "Ptr", hCombo, "Ptr")
        if hdc {
            previousFont := fontHandle ? DllCall("gdi32\SelectObject",
                "Ptr", hdc, "Ptr", fontHandle, "Ptr") : 0
            try {
                metrics := Buffer(60, 0)
                if DllCall("gdi32\GetTextMetricsW", "Ptr", hdc,
                        "Ptr", metrics, "Int") {
                    textHeight := NumGet(metrics, 0, "Int")
                        + NumGet(metrics, 16, "Int")
                }
            } finally {
                if previousFont
                    DllCall("gdi32\SelectObject", "Ptr", hdc,
                        "Ptr", previousFont, "Ptr")
                DllCall("user32\ReleaseDC", "Ptr", hCombo, "Ptr", hdc)
            }
        }
        if textHeight <= 0
            textHeight := Max(16, Round(19 * dpi * UiScaleService.Factor / 96))
        fieldHeight := Max(18, textHeight + Max(2, Round(2 * dpi / 96)))
        listItemHeight := Max(fieldHeight,
            textHeight + Max(4, Round(6 * dpi / 96)))
        if SendMessage(Win32.CB_GETITEMHEIGHT, -1, 0, hCombo) != fieldHeight
            SendMessage(Win32.CB_SETITEMHEIGHT, -1, fieldHeight, hCombo)
        if SendMessage(Win32.CB_GETITEMHEIGHT, 0, 0, hCombo) != listItemHeight
            SendMessage(Win32.CB_SETITEMHEIGHT, 0, listItemHeight, hCombo)
        this.SyncPopupScrollState(hCombo)
        return true
    }

    static SyncPopupScrollState(hCombo, hList := 0, visibleRows := 0) {
        if !hCombo || !DllCall("user32\IsWindow", "Ptr", hCombo, "Int")
            return false
        if !hList
            hList := GetComboBoxThemeHandles(hCombo).List
        if !hList || !DllCall("user32\IsWindow", "Ptr", hList, "Int")
            return false
        itemCount := SendMessage(0x0146, 0, 0, hCombo) ; CB_GETCOUNT：读取总项数
        if itemCount <= 0
            return false
        if visibleRows <= 0 {
            minVisible := SendMessage(0x1702, 0, 0, hCombo) ; CB_GETMINVISIBLE：读取最大可见行数
            maxRows := minVisible > 0 ? minVisible : 30
            visibleRows := Max(1, Min(itemCount, maxRows))
        }
        if itemCount <= visibleRows {
            DllCall("user32\ShowScrollBar", "Ptr", hList, "Int", 1,
                "Int", false, "Int")
            if SendMessage(Win32.CB_GETTOPINDEX, 0, 0, hCombo) != 0
                SendMessage(Win32.CB_SETTOPINDEX, 0, 0, hCombo)
        } else {
            DllCall("user32\ShowScrollBar", "Ptr", hList, "Int", 1,
                "Int", true, "Int")
            currentTop := SendMessage(Win32.CB_GETTOPINDEX, 0, 0, hCombo)
            maxTop := itemCount - visibleRows
            if currentTop > maxTop
                SendMessage(Win32.CB_SETTOPINDEX, maxTop, 0, hCombo)
        }
        return true
    }

    static HandleListWindowPosChanging(hList, lParam) {
        if !lParam || !this.ListHandles.Has(hList)
            return
        hCombo := this.ListHandles[hList]
        if !hCombo || !DllCall("user32\IsWindow", "Ptr", hCombo, "Int")
            return
        flagsOffset := 2 * A_PtrSize + 16
        cyOffset := 2 * A_PtrSize + 12
        yOffset := 2 * A_PtrSize + 4
        flags := NumGet(lParam, flagsOffset, "UInt")
        itemCount := SendMessage(0x0146, 0, 0, hCombo)
        itemHeight := SendMessage(Win32.CB_GETITEMHEIGHT, 0, 0, hCombo)
        if itemCount <= 0 || itemHeight <= 0
            return
        minVisible := SendMessage(0x1702, 0, 0, hCombo)
        maxRows := minVisible > 0 ? minVisible : 30
        desiredRows := Max(1, Min(itemCount, maxRows))
        if !(flags & 0x0001) { ; 非 SWP_NOSIZE 时将弹出高度对齐为整行倍数，消除底部多余空白
            style := DllCall("user32\GetWindowLongPtrW", "Ptr", hList,
                "Int", -16, "Ptr")
            exStyle := DllCall("user32\GetWindowLongPtrW", "Ptr", hList,
                "Int", -20, "Ptr")
            adjustRect := Buffer(16, 0)
            DllCall("user32\AdjustWindowRectEx", "Ptr", adjustRect,
                "UInt", style & ~0x00200000, "Int", 0, "UInt", exStyle, "Int")
            ncHeight := NumGet(adjustRect, 12, "Int")
                - NumGet(adjustRect, 4, "Int")
            comboRect := Buffer(16, 0)
            DllCall("user32\GetWindowRect", "Ptr", hCombo,
                "Ptr", comboRect, "Int")
            comboTop := NumGet(comboRect, 4, "Int")
            proposedY := NumGet(lParam, yOffset, "Int")
            openingAbove := !(flags & 0x0002) && proposedY < comboTop
            maxMonitorRows := desiredRows
            monitor := DllCall("user32\MonitorFromWindow", "Ptr", hCombo,
                "UInt", 2, "Ptr")
            monitorInfo := Buffer(40, 0)
            NumPut("UInt", 40, monitorInfo, 0)
            if monitor && DllCall("user32\GetMonitorInfoW", "Ptr", monitor,
                    "Ptr", monitorInfo, "Int") {
                workTop := NumGet(monitorInfo, 24, "Int")
                workBottom := NumGet(monitorInfo, 32, "Int")
                availablePx := openingAbove
                    ? (comboTop - workTop - ncHeight)
                    : (workBottom - proposedY - ncHeight)
                maxMonitorRows := Max(1, Floor(availablePx / itemHeight))
            }
            visibleRows := Min(desiredRows, maxMonitorRows)
            exactCy := visibleRows * itemHeight + ncHeight
            if openingAbove
                NumPut("Int", comboTop - exactCy, lParam, yOffset)
            NumPut("Int", exactCy, lParam, cyOffset)
            this.SyncPopupScrollState(hCombo, hList, visibleRows)
        } else if (flags & 0x0040) { ; SWP_SHOWWINDOW 阶段再次兜底修正滚动条与顶部索引
            clientRect := Buffer(16, 0)
            visibleRows := desiredRows
            if DllCall("user32\GetClientRect", "Ptr", hList,
                    "Ptr", clientRect, "Int") {
                clientRows := Floor(NumGet(clientRect, 12, "Int") / itemHeight)
                if clientRows >= 1
                    visibleRows := Min(desiredRows, clientRows)
            }
            this.SyncPopupScrollState(hCombo, hList, visibleRows)
        }
    }

    static HandleListShowWindow(hList, shown) {
        if !this.ListHandles.Has(hList)
            return
        hCombo := this.ListHandles[hList]
        if this.ComboStates.Has(hCombo)
            this.ComboStates[hCombo].Dropped := !!shown
        if hCombo && DllCall("user32\IsWindow", "Ptr", hCombo, "Int")
            DllCall("user32\InvalidateRect", "Ptr", hCombo, "Ptr", 0, "Int", 0)
    }

    static GetItemText(hCombo, itemId) {
        if itemId == 0xFFFFFFFF || !hCombo
            || !DllCall("user32\IsWindow", "Ptr", hCombo, "Int")
            return ""
        textLength := SendMessage(Win32.CB_GETLBTEXTLEN, itemId, 0, hCombo)
        if textLength <= 0
            return ""
        textBuffer := Buffer((textLength + 1) * 2, 0)
        if SendMessage(Win32.CB_GETLBTEXT, itemId, textBuffer.Ptr, hCombo) < 0
            return ""
        return Trim(StrGet(textBuffer, "UTF-16"), GetComboBoxDisplayPadding())
    }

    static GetCollapsedVisualColors(hCombo, forceDropped := false,
            forceDisabled := false) {
        dark := UiThemeService.IsDark()
        isDisabled := forceDisabled || (hCombo
            && DllCall("user32\IsWindow", "Ptr", hCombo, "Int")
            && !DllCall("user32\IsWindowEnabled", "Ptr", hCombo, "Int"))
        state := this.ComboStates.Has(hCombo)
            ? this.ComboStates[hCombo] : {Hot: false, Dropped: false}
        isDropped := !isDisabled && (forceDropped || state.Dropped
            || (hCombo && DllCall("user32\IsWindow", "Ptr", hCombo, "Int")
                && SendMessage(Win32.CB_GETDROPPEDSTATE, 0, 0, hCombo) != 0))
        isHot := !isDisabled && !isDropped && state.Hot
        ; 未点击展开时保持低调分隔线边框，不随初始默认焦点高亮；仅在点击展开时显示主题强调边框。
        if isDisabled {
            return {
                Parent: UiThemeService.Color("Window"),
                Fill: UiThemeService.Color("Surface"),
                Border: UiThemeService.Color("Divider"),
                Text: UiThemeService.Color("DisabledText"),
                Chevron: UiThemeService.Color("DisabledText")
            }
        }
        if isDropped {
            return {
                Parent: UiThemeService.Color("Window"),
                Fill: UiThemeService.Color("Input"),
                Border: dark ? "005A9E" : UiThemeService.Color("TabActive"),
                Text: UiThemeService.Color("Text"),
                Chevron: UiThemeService.Color("Text")
            }
        }
        if isHot {
            return {
                Parent: UiThemeService.Color("Window"),
                Fill: dark ? "2D2D30" : UiThemeService.Color("Surface"),
                Border: dark ? "4D4D50" : "94A3B8",
                Text: UiThemeService.Color("Text"),
                Chevron: UiThemeService.Color("Text")
            }
        }
        return {
            Parent: UiThemeService.Color("Window"),
            Fill: UiThemeService.Color("Input"),
            Border: UiThemeService.Color("Divider"),
            Text: UiThemeService.Color("Text"),
            Chevron: UiThemeService.Color("MutedText")
        }
    }

    static FillSolidRect(hdc, left, top, right, bottom, colorHex) {
        if right <= left || bottom <= top
            return
        rect := Buffer(16, 0)
        NumPut("Int", left, "Int", top, "Int", right, "Int", bottom, rect)
        DllCall("gdi32\SetDCBrushColor", "Ptr", hdc,
            "UInt", ColorRefFromHex(colorHex))
        DllCall("user32\FillRect", "Ptr", hdc, "Ptr", rect,
            "Ptr", DllCall("gdi32\GetStockObject", "Int", 18, "Ptr"))
    }

    static DrawCollapsedSurfaceAndChevron(hdc, left, top, right, bottom, dpi,
            colors, drawChevron := true) {
        width := right - left
        height := bottom - top
        if width <= 0 || height <= 0
            return
        if RoundedButtonRenderer.EnsureStarted() {
            graphics := 0
            path := 0
            fillBrush := 0
            borderPen := 0
            chevronPen := 0
            try {
                if !DllCall("gdiplus\GdipCreateFromHDC", "Ptr", hdc,
                        "Ptr*", &graphics, "UInt") && graphics {
                    DllCall("gdiplus\GdipSetSmoothingMode",
                        "Ptr", graphics, "Int", 4)
                    DllCall("gdiplus\GdipSetPixelOffsetMode",
                        "Ptr", graphics, "Int", 4)
                    DllCall("gdiplus\GdipSetCompositingQuality",
                        "Ptr", graphics, "Int", 2)
                    this.FillSolidRect(hdc, left, top, right, bottom,
                        colors.Parent)
                    strokeWidth := Max(1.0, Round(dpi / 96))
                    radius := Max(3.0, Round(4 * dpi / 96))
                    path := RoundedButtonRenderer.CreateRoundedPath(
                        width, height, radius, strokeWidth / 2.0, left, top)
                    if path
                        && !DllCall("gdiplus\GdipCreateSolidFill", "UInt",
                            RoundedButtonRenderer.ColorToArgb(colors.Fill),
                            "Ptr*", &fillBrush, "UInt") && fillBrush
                        && !DllCall("gdiplus\GdipCreatePen1", "UInt",
                            RoundedButtonRenderer.ColorToArgb(colors.Border),
                            "Float", strokeWidth, "Int", 2,
                            "Ptr*", &borderPen, "UInt") && borderPen {
                        DllCall("gdiplus\GdipFillPath", "Ptr", graphics,
                            "Ptr", fillBrush, "Ptr", path)
                        DllCall("gdiplus\GdipDrawPath", "Ptr", graphics,
                            "Ptr", borderPen, "Ptr", path)
                        if drawChevron {
                            chevronStroke := Max(1.2, 1.4 * dpi / 96)
                            if !DllCall("gdiplus\GdipCreatePen1", "UInt",
                                    RoundedButtonRenderer.ColorToArgb(
                                        colors.Chevron),
                                    "Float", chevronStroke, "Int", 2,
                                    "Ptr*", &chevronPen, "UInt")
                                    && chevronPen {
                                DllCall("gdiplus\GdipSetPenStartCap",
                                    "Ptr", chevronPen, "Int", 2)
                                DllCall("gdiplus\GdipSetPenEndCap",
                                    "Ptr", chevronPen, "Int", 2)
                                DllCall("gdiplus\GdipSetPenLineJoin",
                                    "Ptr", chevronPen, "Int", 2)
                                cx := right - Max(12.0, 14.0 * dpi / 96)
                                cy := top + height / 2.0
                                armX := Max(3.5, 4.5 * dpi / 96)
                                armY := Max(2.0, 2.5 * dpi / 96)
                                points := Buffer(24, 0)
                                NumPut("Float", cx - armX,
                                    "Float", cy - armY * 0.5,
                                    "Float", cx,
                                    "Float", cy + armY * 0.5,
                                    "Float", cx + armX,
                                    "Float", cy - armY * 0.5, points)
                                DllCall("gdiplus\GdipDrawLines",
                                    "Ptr", graphics, "Ptr", chevronPen,
                                    "Ptr", points, "Int", 3)
                            }
                        }
                        return
                    }
                }
            } finally {
                if chevronPen
                    DllCall("gdiplus\GdipDeletePen", "Ptr", chevronPen)
                if borderPen
                    DllCall("gdiplus\GdipDeletePen", "Ptr", borderPen)
                if fillBrush
                    DllCall("gdiplus\GdipDeleteBrush", "Ptr", fillBrush)
                if path
                    DllCall("gdiplus\GdipDeletePath", "Ptr", path)
                if graphics
                    DllCall("gdiplus\GdipDeleteGraphics", "Ptr", graphics)
            }
        }
        borderPx := Max(1, Round(dpi / 96))
        this.FillSolidRect(hdc, left, top, right, bottom, colors.Border)
        this.FillSolidRect(hdc, left + borderPx, top + borderPx,
            right - borderPx, bottom - borderPx, colors.Fill)
    }

    static PaintCollapsedComboBox(hCombo, hdc) {
        if !hCombo || !hdc || !DllCall("user32\IsWindow", "Ptr", hCombo, "Int")
            return false
        clientRect := Buffer(16, 0)
        if !DllCall("user32\GetClientRect", "Ptr", hCombo,
                "Ptr", clientRect, "Int")
            return false
        width := NumGet(clientRect, 8, "Int")
        height := NumGet(clientRect, 12, "Int")
        if width <= 0 || height <= 0
            return false
        dpi := DllCall("user32\GetDpiForWindow", "Ptr", hCombo, "UInt")
        if !dpi
            dpi := 96
        colors := this.GetCollapsedVisualColors(hCombo)
        selectedIndex := SendMessage(0x0147, 0, 0, hCombo) ; CB_GETCURSEL：读取当前选中项
        itemText := selectedIndex >= 0
            ? this.GetItemText(hCombo, selectedIndex) : ""
        leftPadding := Max(6, Round(9 * dpi / 96))
        rightPadding := Max(24, Round(28 * dpi / 96))
        memoryDc := DllCall("gdi32\CreateCompatibleDC", "Ptr", hdc, "Ptr")
        bitmap := memoryDc ? DllCall("gdi32\CreateCompatibleBitmap",
            "Ptr", hdc, "Int", width, "Int", height, "Ptr") : 0
        previousBitmap := bitmap ? DllCall("gdi32\SelectObject",
            "Ptr", memoryDc, "Ptr", bitmap, "Ptr") : 0
        targetDc := bitmap ? memoryDc : hdc
        try {
            this.DrawCollapsedSurfaceAndChevron(targetDc, 0, 0, width, height,
                dpi, colors, true)
            this.DrawItemText(targetDc, hCombo, itemText, leftPadding, 0,
                width - rightPadding, height, colors.Text)
            if bitmap {
                DllCall("gdi32\BitBlt", "Ptr", hdc, "Int", 0, "Int", 0,
                    "Int", width, "Int", height, "Ptr", memoryDc,
                    "Int", 0, "Int", 0, "UInt", 0x00CC0020, "Int")
            }
        } finally {
            if previousBitmap
                DllCall("gdi32\SelectObject", "Ptr", memoryDc,
                    "Ptr", previousBitmap, "Ptr")
            if bitmap
                DllCall("gdi32\DeleteObject", "Ptr", bitmap)
            if memoryDc
                DllCall("gdi32\DeleteDC", "Ptr", memoryDc)
        }
        return true
    }

    static DrawItemText(hdc, hCombo, text, left, top, right, bottom,
            colorHex) {
        if text == "" || right <= left || bottom <= top
            return
        fontHandle := hCombo && DllCall("user32\IsWindow", "Ptr", hCombo, "Int")
            ? SendMessage(Win32.WM_GETFONT, 0, 0, hCombo) : 0
        previousFont := fontHandle ? DllCall("gdi32\SelectObject", "Ptr", hdc,
            "Ptr", fontHandle, "Ptr") : 0
        previousMode := DllCall("gdi32\SetBkMode", "Ptr", hdc, "Int", 1, "Int")
        previousColor := DllCall("gdi32\SetTextColor", "Ptr", hdc,
            "UInt", ColorRefFromHex(colorHex), "UInt")
        try {
            textRect := Buffer(16, 0)
            NumPut("Int", left, "Int", top, "Int", right, "Int", bottom,
                textRect)
            ; DT_SINGLELINE | DT_VCENTER | DT_NOPREFIX | DT_END_ELLIPSIS：单行垂直居中并在超长时显示省略号。
            DllCall("user32\DrawTextW", "Ptr", hdc, "Str", text, "Int", -1,
                "Ptr", textRect, "UInt", 0x00008824, "Int")
        } finally {
            DllCall("gdi32\SetTextColor", "Ptr", hdc, "UInt", previousColor)
            DllCall("gdi32\SetBkMode", "Ptr", hdc, "Int", previousMode)
            if previousFont
                DllCall("gdi32\SelectObject", "Ptr", hdc,
                    "Ptr", previousFont, "Ptr")
        }
    }

    static GetPopupHoverBackgroundHex() {
        return UiThemeService.IsDark()
            ? "005A9E"
            : UiThemeService.Color("MenuHover")
    }

    static GetPopupHoverTextHex() {
        return UiThemeService.IsDark()
            ? "FFFFFF"
            : UiThemeService.Color("Text")
    }

    static DrawPopupListRow(hdc, hCombo, itemText, left, top, right, bottom,
            dpi, isSelected, isDisabled) {
        surfaceColor := UiThemeService.Color("Surface")
        textColor := isDisabled
            ? UiThemeService.Color("DisabledText")
            : (isSelected
                ? this.GetPopupHoverTextHex()
                : UiThemeService.Color("Text"))
        this.FillSolidRect(hdc, left, top, right, bottom, surfaceColor)
        if isSelected && !isDisabled {
            hoverColor := this.GetPopupHoverBackgroundHex()
            horizontalInset := Max(2, Round(3 * dpi / 96))
            verticalInset := Max(1, Round(dpi / 96))
            radius := Max(3, Round(4 * dpi / 96))
            if !RoundedButtonRenderer.FillRoundedRectangle(hdc,
                    left + horizontalInset, top + verticalInset,
                    right - horizontalInset, bottom - verticalInset,
                    hoverColor, radius) {
                this.FillSolidRect(hdc, left + horizontalInset,
                    top + verticalInset, right - horizontalInset,
                    bottom - verticalInset, hoverColor)
            }
        }
        horizontalPadding := Max(6, Round(9 * dpi / 96))
        this.DrawItemText(hdc, hCombo, itemText, left + horizontalPadding,
            top, right - horizontalPadding, bottom, textColor)
    }

    static HandleDrawItem(lParam) {
        if !lParam || NumGet(lParam, 0, "UInt") != Win32.ODT_COMBOBOX
            return ""
        itemId := NumGet(lParam, 8, "UInt")
        itemState := NumGet(lParam, 16, "UInt")
        itemHwndOffset := A_PtrSize == 8 ? 24 : 20
        hdcOffset := itemHwndOffset + A_PtrSize
        rectOffset := hdcOffset + A_PtrSize
        hCombo := NumGet(lParam, itemHwndOffset, "Ptr")
        hdc := NumGet(lParam, hdcOffset, "Ptr")
        left := NumGet(lParam, rectOffset, "Int")
        top := NumGet(lParam, rectOffset + 4, "Int")
        right := NumGet(lParam, rectOffset + 8, "Int")
        bottom := NumGet(lParam, rectOffset + 12, "Int")
        if !hdc || right <= left || bottom <= top
            return 1
        dpi := hCombo && DllCall("user32\IsWindow", "Ptr", hCombo, "Int")
            ? DllCall("user32\GetDpiForWindow", "Ptr", hCombo, "UInt")
            : 96
        if !dpi
            dpi := 96
        isComboEdit := (itemState & Win32.ODS_COMBOBOXEDIT) != 0
        isSelected := (itemState & Win32.ODS_SELECTED) != 0
        isDisabled := (itemState & Win32.ODS_DISABLED) != 0
        if isComboEdit {
            if hCombo
                && DllCall("user32\WindowFromDC", "Ptr", hdc, "Ptr") == hCombo {
                this.PaintCollapsedComboBox(hCombo, hdc)
                return 1
            }
            itemText := this.GetItemText(hCombo, itemId)
            colors := this.GetCollapsedVisualColors(hCombo, false, isDisabled)
            this.DrawCollapsedSurfaceAndChevron(hdc, left, top, right, bottom,
                dpi, colors, true)
            leftPadding := Max(6, Round(9 * dpi / 96))
            rightPadding := Max(24, Round(28 * dpi / 96))
            this.DrawItemText(hdc, hCombo, itemText, left + leftPadding,
                top, right - rightPadding, bottom, colors.Text)
            return 1
        }

        itemText := this.GetItemText(hCombo, itemId)
        width := right - left
        height := bottom - top
        memoryDc := DllCall("gdi32\CreateCompatibleDC", "Ptr", hdc, "Ptr")
        if !memoryDc {
            this.DrawPopupListRow(hdc, hCombo, itemText, left, top, right,
                bottom, dpi, isSelected, isDisabled)
            return 1
        }
        bitmap := DllCall("gdi32\CreateCompatibleBitmap", "Ptr", hdc,
            "Int", width, "Int", height, "Ptr")
        if !bitmap {
            DllCall("gdi32\DeleteDC", "Ptr", memoryDc)
            this.DrawPopupListRow(hdc, hCombo, itemText, left, top, right,
                bottom, dpi, isSelected, isDisabled)
            return 1
        }
        previousBitmap := DllCall("gdi32\SelectObject", "Ptr", memoryDc,
            "Ptr", bitmap, "Ptr")
        try {
            this.DrawPopupListRow(memoryDc, hCombo, itemText, 0, 0, width,
                height, dpi, isSelected, isDisabled)
            DllCall("gdi32\BitBlt", "Ptr", hdc, "Int", left, "Int", top,
                "Int", width, "Int", height, "Ptr", memoryDc,
                "Int", 0, "Int", 0, "UInt", 0x00CC0020, "Int")
        } finally {
            if previousBitmap
                DllCall("gdi32\SelectObject", "Ptr", memoryDc,
                    "Ptr", previousBitmap, "Ptr")
            DllCall("gdi32\DeleteObject", "Ptr", bitmap)
            DllCall("gdi32\DeleteDC", "Ptr", memoryDc)
        }
        return 1
    }

    static HandleListColor(deviceContext, listHwnd, *) {
        if !this.ListHandles.Has(listHwnd)
            return
        comboHwnd := this.ListHandles[listHwnd]
        currentHandles := GetComboBoxThemeHandles(comboHwnd)
        if !DllCall("user32\IsWindow", "Ptr", listHwnd, "Int")
                || currentHandles.List != listHwnd {
            this.Unregister(listHwnd)
            return
        }
        this.BackgroundColorRef := ColorRefFromHex(
            UiThemeService.Color("Surface"))
        this.TextColorRef := ColorRefFromHex(UiThemeService.Color("Text"))
        DllCall("gdi32\SetTextColor", "Ptr", deviceContext,
            "UInt", this.TextColorRef)
        DllCall("gdi32\SetBkColor", "Ptr", deviceContext,
            "UInt", this.BackgroundColorRef)
        ; DC_BRUSH 是系统共享画刷，不需要创建或销毁，也不会引入 GDI 资源泄漏。
        DllCall("gdi32\SetDCBrushColor", "Ptr", deviceContext,
            "UInt", this.BackgroundColorRef)
        return DllCall("gdi32\GetStockObject", "Int", 18, "Ptr")
    }
}

DarkComboBoxControlSubclassProc(hWnd, message, wParam, lParam,
        subclassId, referenceData) {
    try {
        switch message {
            case 0x0014: ; 擦除背景消息 WM_ERASEBKGND：交由双缓冲 WM_PAINT 统一绘制
                return 1
            case 0x000F: ; 绘制消息 WM_PAINT：使用自绘圆角外观替代原生双层亮框
                paintStruct := Buffer(A_PtrSize == 8 ? 72 : 64, 0)
                hdc := DllCall("user32\BeginPaint", "Ptr", hWnd,
                    "Ptr", paintStruct, "Ptr")
                try {
                    if hdc
                        DarkComboBoxListThemeRegistry.PaintCollapsedComboBox(
                            hWnd, hdc)
                } finally {
                    DllCall("user32\EndPaint", "Ptr", hWnd,
                        "Ptr", paintStruct, "Int")
                }
                return 0
            case 0x0200: ; 鼠标移动消息 WM_MOUSEMOVE：追踪收起框轻量悬停反馈
                if DarkComboBoxListThemeRegistry.ComboStates.Has(hWnd) {
                    state := DarkComboBoxListThemeRegistry.ComboStates[hWnd]
                    if !state.Hot {
                        state.Hot := true
                        trackEvent := Buffer(A_PtrSize == 8 ? 24 : 16, 0)
                        NumPut("UInt", trackEvent.Size, trackEvent, 0)
                        NumPut("UInt", 2, trackEvent, 4)
                        NumPut("Ptr", hWnd, trackEvent, 8)
                        DllCall("user32\_TrackMouseEvent", "Ptr", trackEvent,
                            "Int")
                        DllCall("user32\InvalidateRect", "Ptr", hWnd,
                            "Ptr", 0, "Int", 0)
                    }
                }
            case 0x02A3: ; 鼠标离开消息 WM_MOUSELEAVE：清除悬停态
                if DarkComboBoxListThemeRegistry.ComboStates.Has(hWnd) {
                    state := DarkComboBoxListThemeRegistry.ComboStates[hWnd]
                    if state.Hot {
                        state.Hot := false
                        DllCall("user32\InvalidateRect", "Ptr", hWnd,
                            "Ptr", 0, "Int", 0)
                    }
                }
            case 0x0082: ; 销毁消息 WM_NCDESTROY：清理下拉框子类状态
                DarkComboBoxListThemeRegistry.HandleComboDestroyed(hWnd)
        }
    } catch {
        ; 不允许 AHK 异常穿过原生子类回调边界。
    }
    result := DllCall("comctl32\DefSubclassProc", "Ptr", hWnd,
        "UInt", message, "UPtr", wParam, "Ptr", lParam, "Ptr")
    try {
        if (message == 0x0007 || message == 0x0008 || message == 0x000A
                || message == 0x0100 || message == 0x0102
                || message == 0x014E || message == 0x014F
                || message == 0x020A)
            && DllCall("user32\IsWindow", "Ptr", hWnd, "Int") {
            DllCall("user32\InvalidateRect", "Ptr", hWnd, "Ptr", 0, "Int", 0)
        }
    } catch {
    }
    return result
}

DarkComboBoxListSubclassProc(hList, message, wParam, lParam,
        subclassId, referenceData) {
    try {
        switch message {
            case 0x0046: ; 位置变更前消息 WM_WINDOWPOSCHANGING：对齐整行高度并修正滚动位置
                DarkComboBoxListThemeRegistry.HandleListWindowPosChanging(
                    hList, lParam)
            case 0x0018: ; 显隐消息 WM_SHOWWINDOW：驱动收起框仅在展开期间高亮边框
                DarkComboBoxListThemeRegistry.HandleListShowWindow(
                    hList, wParam != 0)
            case 0x0082: ; 销毁消息 WM_NCDESTROY：清理弹出列表子类状态
                DarkComboBoxListThemeRegistry.HandleListDestroyed(hList)
        }
    } catch {
        ; 不允许 AHK 异常穿过原生子类回调边界。
    }
    return DllCall("comctl32\DefSubclassProc", "Ptr", hList,
        "UInt", message, "UPtr", wParam, "Ptr", lParam, "Ptr")
}

ApplyDarkComboBoxTheme(hCombo, redrawNow := true) {
    handles := GetComboBoxThemeHandles(hCombo)
    if !handles.Combo || !DllCall("user32\IsWindow", "Ptr",
            handles.Combo, "Int")
        return false

    DarkComboBoxListThemeRegistry.RegisterCombo(handles.Combo)
    ; 设置主题可能重新计算非客户区，之后再次清除边框样式并按当前缩放字体同步行高，
    ; 保证首次显示、字体列表刷新和主题热切换都维持一致的尺寸与外观。
    applied := ApplyDarkControlTheme(handles.Combo,
        UiThemeService.GetComboThemeName(), false)
    RemoveComboBoxBorder(handles.Combo)
    DarkComboBoxListThemeRegistry.SyncItemHeights(handles.Combo)
    if handles.Item
        ApplyDarkControlTheme(handles.Item,
            UiThemeService.GetComboThemeName(), false)
    if handles.List {
        DarkComboBoxListThemeRegistry.Register(handles.List, handles.Combo)
        ApplyDarkControlTheme(handles.List,
            UiThemeService.GetExplorerThemeName(), redrawNow)
    }
    if redrawNow && DllCall("user32\IsWindowVisible", "Ptr",
            handles.Combo, "Int") {
        try DllCall("user32\RedrawWindow", "Ptr", handles.Combo, "Ptr", 0,
            "Ptr", 0, "UInt", 0x485, "Int")
    }
    return applied
}

RemoveComboBoxBorder(hCombo) {
    if !hCombo || !DllCall("user32\IsWindow", "Ptr", hCombo, "Int")
        return false
    static GWL_STYLE := -16
    static GWL_EXSTYLE := -20
    static WS_BORDER := 0x00800000
    static WS_EX_DLGMODALFRAME := 0x00000001
    static WS_EX_CLIENTEDGE := 0x00000200
    static WS_EX_STATICEDGE := 0x00020000
    style := DllCall("user32\GetWindowLongPtrW", "Ptr", hCombo,
        "Int", GWL_STYLE, "Ptr")
    exStyle := DllCall("user32\GetWindowLongPtrW", "Ptr", hCombo,
        "Int", GWL_EXSTYLE, "Ptr")
    borderlessStyle := style & ~WS_BORDER
    borderlessExStyle := exStyle & ~(WS_EX_DLGMODALFRAME
        | WS_EX_CLIENTEDGE | WS_EX_STATICEDGE)
    if borderlessStyle != style
        DllCall("user32\SetWindowLongPtrW", "Ptr", hCombo,
            "Int", GWL_STYLE, "Ptr", borderlessStyle, "Ptr")
    if borderlessExStyle != exStyle
        DllCall("user32\SetWindowLongPtrW", "Ptr", hCombo,
            "Int", GWL_EXSTYLE, "Ptr", borderlessExStyle, "Ptr")
    ; SWP_FRAMECHANGED 让已创建控件立即按新样式重算边缘，不改变位置和层级。
    DllCall("user32\SetWindowPos", "Ptr", hCombo, "Ptr", 0,
        "Int", 0, "Int", 0, "Int", 0, "Int", 0,
        "UInt", 0x0237, "Int")
    return true
}

UnregisterDarkComboBoxTheme(hCombo) {
    handles := GetComboBoxThemeHandles(hCombo)
    DarkComboBoxListThemeRegistry.UnregisterCombo(handles.Combo)
    DarkComboBoxListThemeRegistry.Unregister(handles.List)
}

SetDarkControl(hCtrl) {
    return ApplyDarkControlTheme(hCtrl, UiThemeService.GetExplorerThemeName())
}

MoveAndRefreshResizableText(control, x := "", y := "", width := "",
    height := "") {
    ; Windows STATIC 控件扩大后不一定会重绘先前位于裁剪区外的文本，
    ; BackgroundTrans 会进一步放大这个问题。只在尺寸扩张时同步刷新新控件区域，
    ; 避免窗口拖动期间反复重绘整个客户区。
    if !IsObject(control)
        return false
    try controlHwnd := control.Hwnd
    catch
        return false
    if !controlHwnd || !DllCall("user32\IsWindow", "Ptr", controlHwnd,
        "Int") {
        return false
    }
    try control.GetPos(,, &oldWidth, &oldHeight)
    catch
        return false
    try control.Move(x, y, width, height)
    catch
        return false
    try control.GetPos(,, &newWidth, &newHeight)
    catch
        return false
    if newWidth <= oldWidth && newHeight <= oldHeight
        return true

    ; 控件已使用与父窗口一致的实色背景，可直接让自身整个客户区失效。
    ; 父窗口局部重绘不会可靠地向 STATIC 子控件派发 WM_PAINT；直接同步重绘
    ; 才能保证新扩出的右侧区域重新排版文字，同时不牵连列表和命令栏。
    return DllCall("user32\RedrawWindow", "Ptr", controlHwnd, "Ptr", 0,
        "Ptr", 0, "UInt", Win32.RDW_CONTROL_REFRESH, "Int") != 0
}

SetSingleLineEditHorizontalMargins(hEdit, leftDip := 6, rightDip := 6) {
    if !hEdit || !DllCall("user32\IsWindow", "Ptr", hEdit, "Int")
        return false
    dpi := DllCall("user32\GetDpiForWindow", "Ptr", hEdit, "UInt")
    if !dpi
        dpi := 96
    leftPixels := Max(4, Round(leftDip * dpi / 96))
    rightPixels := Max(4, Round(rightDip * dpi / 96))
    packedMargins := (rightPixels << 16) | (leftPixels & 0xFFFF)
    try SendMessage(Win32.EM_SETMARGINS,
        Win32.EC_LEFTMARGIN | Win32.EC_RIGHTMARGIN,
        packedMargins, hEdit)
    catch
        return false
    return true
}

AddCenteredSingleLineEdit(guiObj, x, y, width, outerHeight, value := "", extraOptions := "", backgroundColor := "") {
    if backgroundColor == ""
        backgroundColor := UiThemeService.Color("Input")
    innerHeight := Max(18, outerHeight - 6)
    innerY := y + Floor((outerHeight - innerHeight) / 2)
    background := guiObj.Add("Text", "x" x " y" y " w" width " h" outerHeight " Background" backgroundColor)
    editOptions := "x" x " y" innerY " w" width " h" innerHeight " Background" backgroundColor " c" UiThemeService.Color("Text") " -E0x200"
    if extraOptions
        editOptions .= " " extraOptions
    inputEditControl := guiObj.Add("Edit", editOptions, value)
    SetSingleLineEditHorizontalMargins(inputEditControl.Hwnd)
    RegisterTextInputControl(inputEditControl)
    RegisterTextInputDecoration(background, inputEditControl)
    return {Background: background, Edit: inputEditControl}
}

ShowSingleLineEditFromStart(inputControl) {
    try textEditHwnd := inputControl.Hwnd
    catch
        return
    if !textEditHwnd || !DllCall("user32\IsWindow", "Ptr", textEditHwnd, "Int")
        return
    SendMessage(Win32.EM_SETSEL, 0, 0, textEditHwnd)
    SendMessage(Win32.EM_SCROLLCARET, 0, 0, textEditHwnd)
}

; Shell 图标查询的最后回退路径只返回真实图标句柄，句柄所有权随返回值交给调用方。

ClearImageListIconCache(imageList) {
    if !imageList || !IsSet(App) || !IsObject(App)
            || !App.HasOwnProp("iconResources")
        return false
    return App.iconResources.ClearImageListCache(imageList)
}

GetFileIconIndex(filePath, IL_ID) {
    if !IL_ID
        return 0
    iconResources := App.iconResources
    if iconResources.HasCachedIcon(IL_ID, filePath)
        return iconResources.GetCachedIcon(IL_ID, filePath)

    iconSource := ParseCustomIconSource(filePath)
    sourcePath := iconSource.Path

    if IsMainImageListTracked(IL_ID) {
        extension := GetCustomIconSourceExtension(filePath)
        if IsRasterImageIconExtension(extension)
            || extension == "svg" || extension == "ani" {
            customImageIcon := CreateCustomImagePaddedIcon(sourcePath,
                iconResources.MainIconPixelSize,
                iconResources.MainIconCellPixelSize)
            try idx := customImageIcon
                ? IL_Add(IL_ID, "HICON:" customImageIcon) : 0
            finally {
                if customImageIcon
                    try DllCall("user32\DestroyIcon", "Ptr",
                        customImageIcon)
            }
            if idx {
                iconResources.StoreCachedIcon(IL_ID, filePath, idx)
                return idx
            }
        }
        useHighQuality := false
        preferredSource := GetPreferredMainIcon(filePath, &useHighQuality)
        if preferredSource {
            try idx := AddIconToImageList(IL_ID, preferredSource,
                useHighQuality)
            finally DllCall("user32\DestroyIcon", "Ptr", preferredSource)
            if idx {
                iconResources.StoreCachedIcon(IL_ID, filePath, idx)
                return idx
            }
        }
    }

    sfi_size := A_PtrSize + 688
    sfi := Buffer(sfi_size)
    flags := 0x100 ; SHGFI_ICON：要求 Shell 返回图标句柄。
    attr := 0
    if !FileExist(sourcePath) {
        flags |= Win32.SHGFI_USEFILEATTRIBUTES
        attr := Win32.FILE_ATTRIBUTE_NORMAL
    }

    if DllCall("shell32\SHGetFileInfoW", "Str", sourcePath, "UInt", attr, "Ptr", sfi, "UInt", sfi_size, "UInt", flags) {
        hIcon := NumGet(sfi, 0, "Ptr")
        if hIcon {
            try idx := AddIconToImageList(IL_ID, hIcon)
            finally DllCall("user32\DestroyIcon", "Ptr", hIcon)
            if idx {
                iconResources.StoreCachedIcon(IL_ID, filePath, idx)
                return idx
            }
        }
    }

    fallbackIconNumber := iconSource.HasIndex && iconSource.Index >= 0
        ? iconSource.Index + 1 : 1
    idx := IL_Add(IL_ID, sourcePath, fallbackIconNumber)
    if idx
        iconResources.StoreCachedIcon(IL_ID, filePath, idx)
    return idx
}
