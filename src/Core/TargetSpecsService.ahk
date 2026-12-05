; 从持久化状态构建目标规格并管理缓存。
; 快捷方式元数据、手动真实目标和启动参数共同决定缓存身份；
; 只有会改变语义的证据才使缓存失效，单纯的读取时间变化不会触发重复解析。

class TargetSpecsService {
    __New(shortcutTargetResolver, normalizeTargetPath) {
        this.ShortcutTargetResolver := shortcutTargetResolver
        this.NormalizeTargetPath := normalizeTargetPath
    }

    StateValue(stateObj, propertyName, defaultValue := "") {
        return IsObject(stateObj) && stateObj.HasOwnProp(propertyName)
            ? stateObj.%propertyName% : defaultValue
    }

    Fingerprint(path, stateObj := "") {
        resolvedTarget := this.StateValue(stateObj, "ResolvedTarget", "")
        activeExecutable := this.StateValue(stateObj,
            "ActiveExecutablePath", "")
        entryExists := !InStr(path, "\") || !!FileExist(path)
        resolvedExists := resolvedTarget != "" && !!FileExist(resolvedTarget)
        activeExists := activeExecutable != ""
            && !!FileExist(activeExecutable)
        values := [path, entryExists ? "1" : "0", resolvedTarget,
            resolvedExists ? "1" : "0",
            activeExecutable, activeExists ? "1" : "0",
            this.StateValue(stateObj, "WorkDir", ""),
            this.StateValue(stateObj, "Args", ""),
            this.StateValue(stateObj, "ShortcutArgs", ""),
            this.StateValue(stateObj, "EnvVars", ""),
            this.StateValue(stateObj, "RuntimePath", ""),
            this.StateValue(stateObj, "RuntimeArgs", ""),
            this.StateValue(stateObj, "RunAsAdmin", 0) ? "1" : "0"]
        fingerprint := ""
        for index, value in values
            fingerprint .= (index > 1 ? Chr(31) : "") String(value)
        return fingerprint
    }

    ShouldUseActiveLaunchPath(configuredPath, entryExists, activePath) {
        if activePath == ""
            return false
        if !entryExists
            return true
        SplitPath(configuredPath, , &configuredDir)
        SplitPath(activePath, , &activeDir)
        if configuredDir == "" || activeDir == ""
            || StrLower(RTrim(configuredDir, "\"))
                == StrLower(RTrim(activeDir, "\"))
            return false
        SplitPath(RTrim(activeDir, "\"), &activeLeaf)
        return RegExMatch(activeLeaf,
            "i)^(?:app[-_.]?|ver[-_.]?|v)?\d+(?:\.\d+)+[a-z0-9._-]*$") != 0
            || RegExMatch(activeLeaf,
                "i)^.+?[._ -]*v?\d+(?:\.\d+)+[a-z0-9._-]*$") != 0
    }

    Build(path, stateObj := "") {
        resolvedTarget := this.StateValue(stateObj, "ResolvedTarget", "")
        activeExecutable := this.NormalizeTargetPath.Call(
            this.StateValue(stateObj, "ActiveExecutablePath", ""))
        entryExists := !InStr(path, "\") || !!FileExist(path)
        activeExists := activeExecutable != ""
            && !!FileExist(activeExecutable) && !DirExist(activeExecutable)
        shortcutInfo := ShortcutDescriptor(path)
        SplitPath(path, , , &extension)
        extension := StrLower(extension)
        if (extension == "lnk" && resolvedTarget == "" && entryExists) {
            shortcutInfo := this.ShortcutTargetResolver.Read(path)
            resolvedTarget := this.ShortcutTargetResolver.ResolveEffective(
                path, true)
        }
        shortcutArguments := this.StateValue(stateObj, "ShortcutArgs", "")
        if (shortcutArguments == "" && shortcutInfo.Readable)
            shortcutArguments := shortcutInfo.Arguments
        shortcutWorkingDirectory := shortcutInfo.Readable
            ? shortcutInfo.WorkingDirectory : ""
        workingDirectory := this.StateValue(stateObj, "WorkDir", "")
        if (workingDirectory == "")
            workingDirectory := shortcutWorkingDirectory
        runtimePath := this.StateValue(stateObj, "RuntimePath", "")
        options := {
            ResolvedTarget: resolvedTarget,
            EntryExists: entryExists,
            ResolvedTargetExists: resolvedTarget != ""
                && !!FileExist(resolvedTarget),
            Arguments: this.StateValue(stateObj, "Args", ""),
            ShortcutArguments: shortcutArguments,
            WorkingDirectory: workingDirectory,
            ShortcutWorkingDirectory: shortcutWorkingDirectory,
            Environment: this.StateValue(stateObj, "EnvVars", ""),
            RuntimePath: runtimePath,
            RuntimeArguments: this.StateValue(stateObj, "RuntimeArgs", ""),
            RunAsAdmin: this.StateValue(stateObj, "RunAsAdmin", false),
            ShortcutReadable: shortcutInfo.Readable,
            ShortcutTargetsGenericLauncher: shortcutInfo.Readable
                && this.ShortcutTargetResolver.IsGenericLauncher(
                    shortcutInfo.TargetPath),
            OneShotHint: this.StateValue(stateObj, "OneShot", false)
        }
        specs := TargetSpecFactory.Create(path, options)
        if (extension != "lnk" && InStr(path, "\") && activeExists
            && runtimePath == "" && !specs.IsOneShot) {
            useActiveLaunch := this.ShouldUseActiveLaunchPath(path,
                entryExists, activeExecutable)
            effectiveLaunchSpec := specs.Launch
            if useActiveLaunch {
                SplitPath(path, , &configuredDir)
                SplitPath(activeExecutable, , &activeDir)
                launchWorkDir := workingDirectory
                if (launchWorkDir == "" || (configuredDir != ""
                    && StrLower(RTrim(launchWorkDir, "\"))
                        == StrLower(RTrim(configuredDir, "\")))) {
                    launchWorkDir := activeDir
                }
                effectiveLaunchSpec := LaunchSpec(
                    TargetSpecFactory.ResolveLaunchKind(activeExecutable),
                    activeExecutable, options.Arguments, launchWorkDir,
                    options.Environment, options.RunAsAdmin, true, false, "",
                    options.RuntimePath, options.RuntimeArguments)
            }
            effectiveProbeSpec := TargetSpecFactory.CreatePathProbe(
                activeExecutable, "已识别升级或转交后的常驻进程路径")
            specs := TargetSpecs(specs.ConfiguredPath, effectiveLaunchSpec,
                effectiveProbeSpec, specs.IsOneShot, activeExecutable)
        }
        return specs
    }

    Get(path, stateObj := "", forceRefresh := false) {
        path := this.NormalizeTargetPath.Call(path)
        fingerprint := this.Fingerprint(path, stateObj)
        if (!forceRefresh && IsObject(stateObj)
            && stateObj.HasOwnProp("TargetSpecs")
            && stateObj.TargetSpecs is TargetSpecs
            && stateObj.HasOwnProp("TargetSpecsFingerprint")
            && stateObj.TargetSpecsFingerprint == fingerprint)
            return stateObj.TargetSpecs
        specs := this.Build(path, stateObj)
        if IsObject(stateObj) {
            stateObj.TargetSpecs := specs
            stateObj.TargetSpecsFingerprint := fingerprint
            stateObj.OneShot := specs.IsOneShot
        }
        return specs
    }
}
