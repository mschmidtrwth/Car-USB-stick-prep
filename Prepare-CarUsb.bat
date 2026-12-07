@echo off
rem Double-click to prepare a USB stick for the car.
rem Options are passed through to the PowerShell script, e.g.:
rem     Prepare-CarUsb.bat -AnalyzeOnly
rem     Prepare-CarUsb.bat -TargetFormat mp3 -Bitrate 192k
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Prepare-CarUsb.ps1" -PauseAtEnd %*
