; DigUp's additions to Tauri's NSIS installer (bundle.windows.nsis.installerHooks).

; Stops any stray helper (`digup.exe`) plus bundled `ffmpeg.exe` / `ffprobe.exe` / `python.exe` / `uv.exe` running out
; of DigUp's install or NPU worker directories without touching unrelated user ffmpeg/python processes.
!macro DIGUP_STOP_HELPERS
  Push $0
  SetShellVarContext current
  System::Call 'Kernel32::SetEnvironmentVariableW(w "DIGUP_INSTDIR", w "$INSTDIR")'
  System::Call 'Kernel32::SetEnvironmentVariableW(w "DIGUP_LOCALAPPDATA", w "$LOCALAPPDATA")'
  ; Kill `digup.exe` process trees first while `digup.exe` is still alive so any child it spawned ends with it.
  nsExec::Exec /TIMEOUT=5000 `"$SYSDIR\taskkill.exe" /F /T /IM digup.exe`
  Pop $0
  ; Sweep any remaining bundled helper/runtime processes out of DigUp's install or NPU worker directories.
  nsExec::Exec /TIMEOUT=10000 `"$SYSDIR\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -NonInteractive -WindowStyle Hidden -Command "$$roots = @(); if ($$env:DIGUP_INSTDIR) { $$roots += ((Join-Path $$env:DIGUP_INSTDIR 'helper').TrimEnd('\') + '\') }; if ($$env:DIGUP_LOCALAPPDATA) { $$roots += ((Join-Path $$env:DIGUP_LOCALAPPDATA 'DigUp\npu-worker').TrimEnd('\') + '\') }; Get-CimInstance Win32_Process -Filter \"Name='digup.exe' OR Name='ffmpeg.exe' OR Name='ffprobe.exe' OR Name='python.exe' OR Name='uv.exe'\" -ErrorAction SilentlyContinue | Where-Object { $$p = $$_.ExecutablePath; $$p -and ($$roots | Where-Object { $$p.StartsWith($$_, [System.StringComparison]::OrdinalIgnoreCase) }) } | ForEach-Object { Stop-Process -Id $$_.ProcessId -Force -ErrorAction SilentlyContinue }"`
  Pop $0
  Pop $0
  Sleep 250
!macroend

; The helper folder is replaced whole: an update would otherwise leave behind what an older version had there and
; this one doesn't (another ffmpeg's DLLs). Stop stray helpers first so locked DLLs don't break manual upgrades.
!macro NSIS_HOOK_PREINSTALL
  !insertmacro DIGUP_STOP_HELPERS
  ${If} $INSTDIR != ""
    RMDir /r "$INSTDIR\helper"
  ${EndIf}
!macroend

; Immediately sync the newly installed OpenVINO worker script into an already-bootstrapped %LOCALAPPDATA%\DigUp\npu-worker
; so upgrades never leave a stale script behind for manual CLI invocations or existing installations.
!macro NSIS_HOOK_POSTINSTALL
  SetShellVarContext current
  ${If} $LOCALAPPDATA != ""
  ${AndIf} $INSTDIR != ""
    ${If} ${FileExists} "$LOCALAPPDATA\DigUp\npu-worker\*.*"
      ${If} ${FileExists} "$INSTDIR\helper\npu-worker\digup_npu_worker.py"
        Delete "$LOCALAPPDATA\DigUp\npu-worker\digup_npu_worker.py"
        CopyFiles /SILENT /FILESONLY "$INSTDIR\helper\npu-worker\digup_npu_worker.py" "$LOCALAPPDATA\DigUp\npu-worker"
      ${EndIf}
      ${If} ${FileExists} "$INSTDIR\helper\npu-worker\pyproject.toml"
        Delete "$LOCALAPPDATA\DigUp\npu-worker\pyproject.toml"
        CopyFiles /SILENT /FILESONLY "$INSTDIR\helper\npu-worker\pyproject.toml" "$LOCALAPPDATA\DigUp\npu-worker"
      ${EndIf}
      RMDir /r "$LOCALAPPDATA\DigUp\npu-worker\__pycache__"
    ${EndIf}
  ${EndIf}
!macroend

; Stop stray helper processes before uninstall removes `$INSTDIR\helper`.
!macro NSIS_HOOK_PREUNINSTALL
  !insertmacro DIGUP_STOP_HELPERS
!macroend

; On a real uninstall (never an update), remove DigUp's autostart registry entries, and when "Delete the application
; data" is checked, also remove DigUp's model (865 MB), its index, and any Intel NPU runtime (npu-worker) under
; %LOCALAPPDATA%\DigUp.
!macro NSIS_HOOK_POSTUNINSTALL
  ${If} $UpdateMode <> 1
    DeleteRegValue HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "DigUp"
    DeleteRegValue HKCU "Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run" "DigUp"
    ${If} $DeleteAppDataCheckboxState = 1
      SetShellVarContext current
      ${If} $LOCALAPPDATA != ""
        RMDir /r "$LOCALAPPDATA\DigUp\Models"
        RMDir /r "$LOCALAPPDATA\DigUp\index"
        RMDir /r "$LOCALAPPDATA\DigUp\npu-worker"
        RMDir /r "$LOCALAPPDATA\DigUp"
      ${EndIf}
    ${EndIf}
  ${EndIf}
!macroend
