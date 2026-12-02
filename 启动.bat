@echo off
rem SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
setlocal
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -STA -NoProfile -ExecutionPolicy Bypass -File "%~dp0RamCacheGui.ps1"
if errorlevel 1 pause
