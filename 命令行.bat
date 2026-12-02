@echo off
rem SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
setlocal
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0RamCache.ps1"
pause
