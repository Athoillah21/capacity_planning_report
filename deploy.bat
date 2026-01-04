@echo off
echo ========================================
echo  Capacity Planning Report - GitHub Push
echo ========================================
echo.

cd /d "%~dp0"

:: Check if git is installed
git --version >nul 2>&1
if errorlevel 1 (
    echo ERROR: Git is not installed or not in PATH
    pause
    exit /b 1
)

:: Initialize git if not already done
if not exist ".git" (
    echo Initializing Git repository...
    git init
    git branch -M main
)

:: Add remote if not exists
git remote get-url origin >nul 2>&1
if errorlevel 1 (
    echo Adding remote origin...
    git remote add origin https://github.com/Athoillah21/capacity_planning_report.git
) else (
    echo Updating remote origin...
    git remote set-url origin https://github.com/Athoillah21/capacity_planning_report.git
)

:: Add all files
echo.
echo Adding files...
git add .

:: Commit
echo.
set /p COMMIT_MSG="Enter commit message (or press Enter for default): "
if "%COMMIT_MSG%"=="" set COMMIT_MSG=Update capacity planning scripts

echo Committing: %COMMIT_MSG%
git commit -m "%COMMIT_MSG%"

:: Push
echo.
echo Pushing to GitHub...
git push -u origin main

if errorlevel 1 (
    echo.
    echo Push failed. Trying with force...
    git push -u origin main --force
)

echo.
echo ========================================
echo  Done! Check: https://github.com/Athoillah21/capacity_planning_report
echo ========================================
pause
