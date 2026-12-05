; 用户可选的界面缩放。Windows DPI 仍由系统负责，这里只对应用自己的
; 96-DPI 逻辑布局做二次缩放，避免改变进程识别和图标 DPI 资源语义。
class UiScaleService {
    static Requested := 100
    static Factor := 1.0
    static Choices := [80, 90, 100, 110, 125, 150, 175, 200]
    static FontHandles := Map()
    static FontOwners := Map()
    static BaseFontHandles := Map()
    static AppliedWindows := Map()
    static ScaledControls := Map()

    static Configure(value := 100) {
        normalized := this.Normalize(value, 100)
        this.Requested := normalized
        this.Factor := normalized / 100
        return normalized
    }

    static ReadConfiguredScale(configPath) {
        configured := 100
        try configured := IniRead(configPath, "Settings", "UiScale", 100)
        return this.Normalize(configured, 100)
    }

    static Normalize(value, fallback := 100) {
        try parsed := Integer(value)
        catch
            return fallback
        for choice in this.Choices {
            if parsed == choice
                return choice
        }
        return fallback
    }

    static GetRequested() {
        return this.Requested
    }

    static GetFactor() {
        return this.Factor
    }

    static GetChoices() {
        result := []
        for choice in this.Choices
            result.Push(choice)
        return result
    }

    static Scale(value) {
        return Round(Number(value) * this.Factor)
    }

    static Unscale(value) {
        if !this.Factor
            return Round(Number(value))
        return Round(Number(value) / this.Factor)
    }

    static ScaleShowOptions(options) {
        if this.Factor == 1
            return options
        text := Trim(String(options))
        text := this.ReplaceDimensionOption(text, "w")
        text := this.ReplaceDimensionOption(text, "h")
        return text
    }

    static ReplaceDimensionOption(text, optionName) {
        pattern := "i)(?<![A-Za-z])" optionName "(\d+)"
        result := ""
        searchPosition := 1
        while RegExMatch(text, pattern, &match, searchPosition) {
            result .= SubStr(text, searchPosition,
                match.Pos[0] - searchPosition) . optionName
                . this.Scale(match[1])
            searchPosition := match.Pos[0] + match.Len[0]
        }
        return result SubStr(text, searchPosition)
    }

    ; AHK 的 GUI 坐标是逻辑坐标，应用自己的缩放必须在窗口映射后对所有
    ; 子控件做一次统一变换。基准字体由控件自身提供，不依赖具体窗口类型。
    static ApplyWindow(guiObj) {
        if this.Factor == 1 || !IsObject(guiObj)
            return false
        try {
            if IsSet(Main) && IsObject(Main) && Main.HasOwnProp("gui")
                && Main.gui == guiObj
                return false
        }
        try parentHwnd := guiObj.Hwnd
        catch
            return false
        if !parentHwnd || !DllCall("user32\IsWindow", "Ptr", parentHwnd, "Int")
            return false
        controls := this.GetChildControlHwnds(parentHwnd)
        if !controls.Length
            return false
        origin := Buffer(8, 0)
        if !DllCall("user32\ClientToScreen", "Ptr", parentHwnd,
                "Ptr", origin, "Int")
            return false
        originX := NumGet(origin, 0, "Int")
        originY := NumGet(origin, 4, "Int")
        pendingMoves := []
        rect := Buffer(16, 0)
        for childHwnd in controls {
            if this.ScaledControls.Has(childHwnd)
                continue
            if !DllCall("user32\GetWindowRect", "Ptr", childHwnd,
                    "Ptr", rect, "Int")
                continue
            x := this.Scale(NumGet(rect, 0, "Int") - originX)
            y := this.Scale(NumGet(rect, 4, "Int") - originY)
            width := this.Scale(NumGet(rect, 8, "Int")
                - NumGet(rect, 0, "Int"))
            height := this.Scale(NumGet(rect, 12, "Int")
                - NumGet(rect, 4, "Int"))
            this.ScaleControlFont(childHwnd, parentHwnd, false)
            this.ScaledControls[childHwnd] := parentHwnd
            pendingMoves.Push({
                Hwnd: childHwnd,
                DirectChild: DllCall("user32\GetParent", "Ptr", childHwnd,
                    "Ptr") == parentHwnd,
                X: x, Y: y, Width: width, Height: height
            })
        }
        if !pendingMoves.Length
            return true
        deferred := DllCall("user32\BeginDeferWindowPos", "Int",
            pendingMoves.Length, "Ptr")
        for item in pendingMoves {
            if deferred && item.DirectChild {
                deferred := DllCall("user32\DeferWindowPos", "Ptr", deferred,
                    "Ptr", item.Hwnd, "Ptr", 0, "Int", item.X, "Int", item.Y,
                    "Int", item.Width, "Int", item.Height,
                    "UInt", 0x0014, "Ptr")
            }
        }
        batchApplied := deferred
            && DllCall("user32\EndDeferWindowPos", "Ptr", deferred, "Int") != 0
        for item in pendingMoves {
            if !batchApplied || !item.DirectChild {
                DllCall("user32\SetWindowPos", "Ptr", item.Hwnd, "Ptr", 0,
                    "Int", item.X, "Int", item.Y,
                    "Int", item.Width, "Int", item.Height,
                    "UInt", 0x0014, "Int")
            }
        }
        if DllCall("user32\IsWindowVisible", "Ptr", parentHwnd, "Int") {
            cloakState := 0
            try DllCall("dwmapi\DwmGetWindowAttribute", "Ptr", parentHwnd,
                "Int", 14, "UInt*", &cloakState, "Int", 4, "Int")
            if cloakState
                DllCall("user32\InvalidateRect", "Ptr", parentHwnd,
                    "Ptr", 0, "Int", 1)
            else
                DllCall("user32\RedrawWindow", "Ptr", parentHwnd, "Ptr", 0,
                    "Ptr", 0, "UInt", 0x0185, "Int")
        }
        this.AppliedWindows[parentHwnd] := true
        return true
    }

    static ScaleControlFont(hWnd, ownerHwnd := 0, redrawFont := true) {
        oldHandle := this.FontHandles.Has(hWnd) ? this.FontHandles[hWnd] : 0
        currentFont := SendMessage(0x0031, 0, 0, hWnd)
        if !currentFont
            return false
        if oldHandle && currentFont == oldHandle
            && this.BaseFontHandles.Has(hWnd)
            sourceFont := this.BaseFontHandles[hWnd]
        else {
            sourceFont := currentFont
            this.BaseFontHandles[hWnd] := currentFont
        }
        logFont := Buffer(92, 0)
        if !DllCall("gdi32\GetObjectW", "Ptr", sourceFont, "Int", 92,
                "Ptr", logFont)
            return false
        height := NumGet(logFont, 0, "Int")
        width := NumGet(logFont, 4, "Int")
        NumPut("Int", height < 0 ? -this.Scale(-height) : this.Scale(height),
            logFont, 0)
        NumPut("Int", width ? this.Scale(width) : 0, logFont, 4)
        scaledFont := DllCall("gdi32\CreateFontIndirectW", "Ptr", logFont,
            "Ptr")
        if !scaledFont
            return false
        if !ownerHwnd
            ownerHwnd := DllCall("user32\GetAncestor", "Ptr", hWnd,
                "UInt", 2, "Ptr")
        DllCall("user32\SendMessageW", "Ptr", hWnd, "UInt", 0x0030,
            "Ptr", scaledFont, "Ptr", redrawFont ? 1 : 0,
            "Ptr") ; WM_SETFONT：批量缩放时延后重绘，单控件切换时立即刷新。
        this.FontHandles[hWnd] := scaledFont
        if ownerHwnd
            this.FontOwners[hWnd] := ownerHwnd
        if oldHandle && oldHandle != scaledFont
            try DllCall("gdi32\DeleteObject", "Ptr", oldHandle)
        return true
    }

    static RescaleWindowFonts(guiObj) {
        if !IsObject(guiObj)
            return false
        try parentHwnd := guiObj.Hwnd
        catch
            return false
        if !parentHwnd || !DllCall("user32\IsWindow", "Ptr", parentHwnd, "Int")
            return false
        if this.Factor == 1 {
            for childHwnd in this.GetChildControlHwnds(parentHwnd) {
                if !this.FontHandles.Has(childHwnd)
                    continue
                currentFont := SendMessage(0x0031, 0, 0, childHwnd)
                if currentFont == this.FontHandles[childHwnd]
                    && this.BaseFontHandles.Has(childHwnd) {
                    baseFont := this.BaseFontHandles[childHwnd]
                    if baseFont
                        && DllCall("gdi32\GetObjectType", "Ptr", baseFont,
                            "UInt") == 6 {
                        DllCall("user32\SendMessageW", "Ptr", childHwnd,
                            "UInt", 0x0030, "Ptr", baseFont, "Ptr", true,
                            "Ptr")
                    }
                }
            }
            this.ReleaseWindow(parentHwnd)
            return false
        }
        controls := this.GetChildControlHwnds(parentHwnd)
        if !controls.Length
            return false
        for childHwnd in controls
            this.ScaleControlFont(childHwnd, parentHwnd)
        return true
    }

    static ForgetWindowControls(guiObj) {
        if !IsObject(guiObj)
            return false
        try parentHwnd := guiObj.Hwnd
        catch
            return false
        for childHwnd in this.GetChildControlHwnds(parentHwnd)
            if this.ScaledControls.Has(childHwnd)
                this.ScaledControls.Delete(childHwnd)
        staleControls := []
        for childHwnd, ownerHwnd in this.ScaledControls {
            if ownerHwnd == parentHwnd
                || !DllCall("user32\IsWindow", "Ptr", childHwnd, "Int")
                staleControls.Push(childHwnd)
        }
        for childHwnd in staleControls
            this.ScaledControls.Delete(childHwnd)
        return true
    }

    static ReleaseWindow(hWnd) {
        if this.AppliedWindows.Has(hWnd)
            this.AppliedWindows.Delete(hWnd)
        handles := []
        for childHwnd, fontHandle in this.FontHandles {
            ownerHwnd := this.FontOwners.Has(childHwnd)
                ? this.FontOwners[childHwnd] : 0
            isAlive := DllCall("user32\IsWindow", "Ptr", childHwnd, "Int")
            rootHwnd := isAlive
                ? DllCall("user32\GetAncestor", "Ptr", childHwnd,
                    "UInt", 2, "Ptr") : 0
            if childHwnd == hWnd || ownerHwnd == hWnd || rootHwnd == hWnd
                || !isAlive
                handles.Push({Hwnd: childHwnd, Font: fontHandle,
                    IsAlive: isAlive})
        }
        for entry in handles {
            this.FontHandles.Delete(entry.Hwnd)
            if this.FontOwners.Has(entry.Hwnd)
                this.FontOwners.Delete(entry.Hwnd)
            if this.BaseFontHandles.Has(entry.Hwnd)
                this.BaseFontHandles.Delete(entry.Hwnd)
            if this.ScaledControls.Has(entry.Hwnd)
                this.ScaledControls.Delete(entry.Hwnd)
            if !entry.IsAlive
                || SendMessage(0x0031, 0, 0, entry.Hwnd) != entry.Font
                try DllCall("gdi32\DeleteObject", "Ptr", entry.Font)
        }
        staleControls := []
        for childHwnd, ownerHwnd in this.ScaledControls {
            if childHwnd == hWnd || ownerHwnd == hWnd
                || !DllCall("user32\IsWindow", "Ptr", childHwnd, "Int")
                staleControls.Push(childHwnd)
        }
        for childHwnd in staleControls
            this.ScaledControls.Delete(childHwnd)
    }

    static GetChildControlHwnds(parentHwnd) {
        if !parentHwnd || !DllCall("user32\IsWindow", "Ptr", parentHwnd, "Int")
            return []
        hiddenBefore := A_DetectHiddenWindows
        DetectHiddenWindows(true)
        try return WinGetControlsHwnd("ahk_id " parentHwnd)
        catch
            return []
        finally DetectHiddenWindows(hiddenBefore)
    }
}

ScaleApplicationShowOptions(options) {
    return UiScaleService.ScaleShowOptions(options)
}

ApplyApplicationWindowScale(guiObj) {
    return UiScaleService.ApplyWindow(guiObj)
}

ReleaseApplicationWindowScale(hWnd) {
    return UiScaleService.ReleaseWindow(hWnd)
}

ForgetApplicationWindowControls(guiObj) {
    return UiScaleService.ForgetWindowControls(guiObj)
}
