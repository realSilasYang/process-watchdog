; 短生命周期 GUI 的统一所有权与关闭基类。
; 创建下级窗口时申请层级租约，关闭时先恢复直接上级，再销毁当前窗口并清理控件注册；
; 原生窗口被外部销毁和显式 Close 最终都汇合到同一幂等收尾路径。

class ManagedWindowLifecycle {
    __New(callbacks, hierarchy, guiFactory := "", windowValidator := "") {
        if !IsObject(hierarchy)
            throw TypeError("窗口层级管理器无效")
        this.Hierarchy := hierarchy
        this.RestoreInteractionsCallback := this.RequireCallback(callbacks,
            "RestoreInteractions")
        this.HideTransientWindowsCallback := this.RequireCallback(callbacks,
            "HideTransientWindows")
        this.UnregisterControlsCallback := this.RequireCallback(callbacks,
            "UnregisterControls")
        this.ReleaseIconsCallback := this.RequireCallback(callbacks,
            "ReleaseIcons")
        this.RefreshAfterShowCallback := this.OptionalCallback(callbacks,
            "RefreshAfterShow")
        this.ResetInteractionsCallback := this.OptionalCallback(callbacks,
            "ResetInteractions")
        this.GuiFactory := IsObject(guiFactory) ? guiFactory
            : ObjBindMethod(this, "CreateNativeGui")
        this.WindowValidator := IsObject(windowValidator) ? windowValidator
            : ObjBindMethod(this, "IsNativeWindow")
    }

    RequireCallback(callbacks, name) {
        if !IsObject(callbacks) || !callbacks.HasOwnProp(name)
            || !IsObject(callbacks.%name%)
            throw TypeError("缺少窗口生命周期回调: " name)
        return callbacks.%name%
    }

    OptionalCallback(callbacks, name) {
        if !IsObject(callbacks) || !callbacks.HasOwnProp(name)
            return ""
        if !IsObject(callbacks.%name%)
            throw TypeError("窗口生命周期回调无效: " name)
        return callbacks.%name%
    }

    PrepareForCreate() {
        this.CallSafely(this.RestoreInteractionsCallback)
        this.CallSafely(this.HideTransientWindowsCallback)
    }

    CreateGui(options, title) {
        return this.GuiFactory.Call(Trim(options), title)
    }

    IsWindow(hwnd) {
        if !hwnd
            return false
        try return !!this.WindowValidator.Call(hwnd)
        catch
            return false
    }

    UnregisterControls(hwnd) {
        if hwnd
            this.CallSafely(this.UnregisterControlsCallback, hwnd)
    }

    ReleaseIcons(hwnd) {
        if hwnd
            this.CallSafely(this.ReleaseIconsCallback, hwnd)
    }

    RefreshAfterShow(guiObj) {
        if IsObject(this.RefreshAfterShowCallback)
            this.CallSafely(this.RefreshAfterShowCallback, guiObj)
    }

    ResetInteractions(hwnd) {
        if hwnd && IsObject(this.ResetInteractionsCallback)
            this.CallSafely(this.ResetInteractionsCallback, hwnd)
    }

    CallSafely(callback, args*) {
        try callback.Call(args*)
    }

    CreateNativeGui(options, title) {
        return Gui(options, title)
    }

    IsNativeWindow(hwnd) {
        return DllCall("user32\IsWindow", "Ptr", hwnd, "Int") != 0
    }
}

class ManagedWindow {
    static Lifecycle := ""

    gui := ""
    ownerLease := ""
    warmKeepAlive := false
    warmHidden := false
    warmDpi := 0

    static ConfigureLifecycle(lifecycle) {
        if !(lifecycle is ManagedWindowLifecycle)
            throw TypeError("托管窗口生命周期适配器无效")
        this.Lifecycle := lifecycle
        return lifecycle
    }

    GetLifecycle() {
        if !(ManagedWindow.Lifecycle is ManagedWindowLifecycle)
            throw Error("托管窗口生命周期尚未配置")
        return ManagedWindow.Lifecycle
    }

    IsOpen() {
        if !this.gui || this.warmHidden
            return false
        lifecycle := this.GetLifecycle()
        try hwnd := this.gui.Hwnd
        catch
            hwnd := 0
        if lifecycle.IsWindow(hwnd)
            return true

        this.gui := ""
        closeContext := this.ReleaseOwner()
        try {
            if hwnd {
                lifecycle.UnregisterControls(hwnd)
                lifecycle.ReleaseIcons(hwnd)
            }
        } finally lifecycle.Hierarchy.CompleteClose(closeContext)
        return false
    }

    ShowExisting() {
        if !this.IsOpen()
            return false
        lifecycle := this.GetLifecycle()
        lifecycle.Hierarchy.PrepareChildRestore(this.gui.Hwnd)
        if lifecycle.Hierarchy.IsOwnerLocked(this.gui) {
            lifecycle.Hierarchy.ActivateTopOwned(this.gui)
            return true
        }
        if Type(this.gui) == "Gui" {
            this.gui.Show("NoActivate")
            hwnd := this.gui.Hwnd
            DllCall("user32\SetActiveWindow", "Ptr", hwnd, "Ptr")
            foreground := DllCall("user32\GetForegroundWindow", "Ptr")
            foregroundPid := 0
            if foreground
                DllCall("user32\GetWindowThreadProcessId", "Ptr", foreground,
                    "UInt*", &foregroundPid, "UInt")
            if !foreground || foregroundPid == DllCall(
                    "kernel32\GetCurrentProcessId", "UInt")
                DllCall("user32\SetForegroundWindow", "Ptr", hwnd, "Int")
        } else {
            this.gui.Show()
        }
        lifecycle.RefreshAfterShow(this.gui)
        return true
    }

    CreateStandaloneGui(options, title) {
        lifecycle := this.GetLifecycle()
        lifecycle.PrepareForCreate()
        this.ReleaseStaleOwner(lifecycle)
        try this.gui := lifecycle.CreateGui(options, title)
        catch as createErr {
            this.gui := ""
            throw createErr
        }
        return true
    }

    CreateOwnedGui(ownerGui, options, title) {
        lifecycle := this.GetLifecycle()
        lifecycle.PrepareForCreate()
        this.ReleaseStaleOwner(lifecycle)
        try this.gui := lifecycle.CreateGui(
            "+Owner" ownerGui.Hwnd " " options, title)
        catch as createErr {
            this.gui := ""
            throw createErr
        }
        this.ownerLease := lifecycle.Hierarchy.Acquire(ownerGui,
            this.gui.Hwnd)
        if !this.ownerLease {
            this.DestroyGui()
            return false
        }
        return true
    }

    HasWarmGui(referenceGui := "") {
        if !this.warmKeepAlive || !this.gui
            return false
        lifecycle := this.GetLifecycle()
        try hwnd := this.gui.Hwnd
        catch
            hwnd := 0
        if !lifecycle.IsWindow(hwnd) {
            this.DestroyWarmGui()
            return false
        }
        if this.warmDpi && IsObject(referenceGui) {
            referenceDpi := this.ReadGuiDpi(referenceGui)
            if referenceDpi && referenceDpi != this.warmDpi {
                this.DestroyWarmGui()
                return false
            }
        }
        return true
    }

    CreateWarmStandaloneGui(options, title) {
        lifecycle := this.GetLifecycle()
        this.ReleaseStaleOwner(lifecycle)
        try this.gui := lifecycle.CreateGui(options, title)
        catch as createErr {
            this.gui := ""
            this.warmKeepAlive := false
            this.warmHidden := false
            this.warmDpi := 0
            throw createErr
        }
        this.warmKeepAlive := true
        this.warmHidden := true
        this.warmDpi := this.ReadGuiDpi(this.gui)
        return true
    }

    CreateWarmOwnedGui(ownerGui, options, title) {
        lifecycle := this.GetLifecycle()
        this.ReleaseStaleOwner(lifecycle)
        ownerOption := IsObject(ownerGui) && ownerGui.HasOwnProp("Hwnd")
            && ownerGui.Hwnd ? "+Owner" ownerGui.Hwnd " " : ""
        try this.gui := lifecycle.CreateGui(ownerOption options, title)
        catch as createErr {
            this.gui := ""
            this.warmKeepAlive := false
            this.warmHidden := false
            this.warmDpi := 0
            throw createErr
        }
        if Type(this.gui) == "Gui"
            DllCall("user32\SetWindowLongPtrW", "Ptr", this.gui.Hwnd,
                "Int", -8, "Ptr", 0, "Ptr") ; GWLP_HWNDPARENT：后台预热态先解除原生 Owner 关联。
        this.warmKeepAlive := true
        this.warmHidden := true
        this.warmDpi := this.ReadGuiDpi(IsObject(ownerGui) ? ownerGui : this.gui)
        return true
    }

    ActivateWarmStandaloneGui() {
        if !this.HasWarmGui()
            return false
        lifecycle := this.GetLifecycle()
        lifecycle.PrepareForCreate()
        this.ReleaseStaleOwner(lifecycle)
        this.warmHidden := false
        return true
    }

    ActivateWarmOwnedGui(ownerGui) {
        if !IsObject(ownerGui) || !this.HasWarmGui(ownerGui)
            return false
        lifecycle := this.GetLifecycle()
        lifecycle.PrepareForCreate()
        this.ReleaseStaleOwner(lifecycle)
        hwnd := this.gui.Hwnd
        if Type(this.gui) == "Gui"
            DllCall("user32\SetWindowLongPtrW", "Ptr", hwnd,
                "Int", -8, "Ptr", ownerGui.Hwnd, "Ptr") ; GWLP_HWNDPARENT：激活前绑定当前直接上级。
        this.ownerLease := lifecycle.Hierarchy.Acquire(ownerGui, hwnd)
        if !this.ownerLease {
            if Type(this.gui) == "Gui"
                DllCall("user32\SetWindowLongPtrW", "Ptr", hwnd,
                    "Int", -8, "Ptr", 0, "Ptr")
            this.warmHidden := true
            return false
        }
        this.warmHidden := false
        return true
    }

    HideWarmGui() {
        if !this.warmKeepAlive || !this.gui {
            this.DestroyGui()
            return false
        }
        lifecycle := this.GetLifecycle()
        try hwnd := this.gui.Hwnd
        catch
            hwnd := 0
        if !lifecycle.IsWindow(hwnd) {
            this.DestroyWarmGui()
            return false
        }
        wasAbnormalPlacement := Type(this.gui) == "Gui"
            && (DllCall("user32\IsIconic", "Ptr", hwnd, "Int") != 0
                || DllCall("user32\IsZoomed", "Ptr", hwnd, "Int") != 0)
        if wasAbnormalPlacement {
            this.DestroyWarmGui()
            if this.HasMethod("Prewarm")
                SetTimer(ObjBindMethod(this, "Prewarm"), -10)
            return true
        }
        closeContext := this.ReleaseOwner()
        try {
            lifecycle.ResetInteractions(hwnd)
            try this.gui.Hide()
            if Type(this.gui) == "Gui"
                DllCall("user32\SetWindowLongPtrW", "Ptr", hwnd,
                    "Int", -8, "Ptr", 0, "Ptr") ; GWLP_HWNDPARENT：隐藏驻留期间解除原生 Owner。
            this.warmHidden := true
        } finally lifecycle.Hierarchy.CompleteClose(closeContext)
        return true
    }

    DestroyWarmGui() {
        this.warmKeepAlive := false
        this.warmHidden := false
        this.warmDpi := 0
        this.DestroyGui()
    }

    ReadGuiDpi(guiObj) {
        if !IsObject(guiObj) || Type(guiObj) != "Gui"
            return 0
        try hwnd := guiObj.Hwnd
        catch
            return 0
        if !hwnd || !DllCall("user32\IsWindow", "Ptr", hwnd, "Int")
            return 0
        try return DllCall("user32\GetDpiForWindow", "Ptr", hwnd, "UInt")
        catch
            return 0
    }

    ReleaseStaleOwner(lifecycle) {
        if !this.ownerLease
            return
        closeContext := this.ReleaseOwner()
        lifecycle.Hierarchy.CompleteClose(closeContext)
    }

    ReleaseOwner() {
        if !this.ownerLease
            return ""
        lifecycle := this.GetLifecycle()
        ownerLease := this.ownerLease
        this.ownerLease := ""
        return lifecycle.Hierarchy.Release(ownerLease)
    }

    DestroyGui() {
        this.warmHidden := false
        this.warmDpi := 0
        if !this.gui && !this.ownerLease
            return
        lifecycle := this.GetLifecycle()
        ; 标准模态关闭顺序：先恢复直接上级，再销毁下级，最后交还前台焦点。
        closeContext := this.ReleaseOwner()
        try {
            if !this.gui
                return
            guiObj := this.gui
            this.gui := ""
            try hwnd := guiObj.Hwnd
            catch
                hwnd := 0
            try {
                lifecycle.UnregisterControls(hwnd)
                try guiObj.Destroy()
            } finally lifecycle.ReleaseIcons(hwnd)
        } finally lifecycle.Hierarchy.CompleteClose(closeContext)
    }
}
