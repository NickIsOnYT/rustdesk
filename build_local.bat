@echo off
rem Double-clickable wrapper for build_local.sh (Git Bash).
rem Usage: build_local.bat [all^|windows^|android]  (default: all)
title Localdesk build
cd /d "%~dp0"

rem Prefer real Git for Windows installs. Do NOT use `where bash` first:
rem C:\Windows\System32\bash.exe and the WindowsApps stub are WSL launchers
rem and will fail with "execvpe(/bin/bash) failed".
set "BASH_EXE="
if exist "C:\Program Files\Git\bin\bash.exe" set "BASH_EXE=C:\Program Files\Git\bin\bash.exe"
if not defined BASH_EXE if exist "C:\Program Files (x86)\Git\bin\bash.exe" set "BASH_EXE=C:\Program Files (x86)\Git\bin\bash.exe"
if not defined BASH_EXE if exist "%LOCALAPPDATA%\Programs\Git\bin\bash.exe" set "BASH_EXE=%LOCALAPPDATA%\Programs\Git\bin\bash.exe"
if not defined BASH_EXE (
    rem Last resort: a `bash` on PATH that is NOT the WSL/Store stub.
    for /f "delims=" %%B in ('where bash 2^>nul') do (
        echo %%B | findstr /i /c:"system32" /c:"windowsapps" >nul
        if errorlevel 1 (
            set "BASH_EXE=%%B"
            goto :found_bash
        )
    )
)
:found_bash

if not defined BASH_EXE (
    echo ERROR: Git Bash not found. Install Git for Windows.
    pause
    exit /b 1
)

"%BASH_EXE%" -lc "./build_local.sh %*"
set "RC=%ERRORLEVEL%"

echo.
if "%RC%"=="0" (
    echo Build finished. Artifacts are in the builds\ folder.
) else (
    echo Build FAILED with exit code %RC%.
)
pause
exit /b %RC%
