#Requires -Version 5.1
<#
.SYNOPSIS
    ./bin 配下に、各ツールのCLIコマンドを呼び出す薄い起動シムを再生成する（Windows/Linux両対応）。

.DESCRIPTION
    tools/*/pyproject.toml の [project.scripts] に登録されたコマンド名とエントリポイント
    (例: ipcalc = "ipcalc.cli:main") を検出し、実行しているOSに応じて次のいずれかにシムを
    生成する。

        bin/windows/<name>.ps1   (Windows)
        bin/linux/<name>.sh      (Linux/Unix、実行権限を付与)

    このプロジェクトでは PyInstaller/Nuitka 等による .exe 化は一切行っていない。また、
    pip/uv が console_scripts から自動生成する launcher(.exe) にも依存しない
    （ワークスペース構成では、そもそも各ツールがその形で venv にインストールされるとは
    限らないため）。シムは、ワークスペース共有venvのpythonインタプリタを
    `-m <モジュール>` で直接起動するだけの薄いラッパーである。

    pyproject.toml の [tool.booyaa] で次の指定ができる。
        own-venv = true   共有venvではなく tools/<ツール>/.venv を使う（bootstrapが作成する）
        os = "windows"    そのOSでだけシムを作る（"windows" または "linux"）

    呼び出し対象モジュール（[project.scripts] の "モジュール:関数" の "モジュール" 部分）は、
    `python -m <モジュール>` で起動できるように `if __name__ == "__main__":` から
    エントリポイント関数を呼び出す作りになっている必要がある（各ツール実装側の規約）。

    開発時（新しいツールを追加した直後）も、ユーザーの初回セットアップ時も、このスクリプト
    (update-bin.ps1) を実行するという同じ手順で対応できる（bootstrap.ps1 / new-tool.ps1 の
    どちらからも呼ばれる）。

    実行OSは自動判定され、そのOSに対応するサブディレクトリ（bin/windows または bin/linux）だけが
    更新される。もう一方のOS用サブディレクトリが（別マシンでの実行結果や共有領域経由で）既に
    存在していても、そちらには触れない。

    【2026-09-12訂正】以前は「PowerShellでは.ps1はコマンド名だけでは実行できず、拡張子まで
    入力する必要がある」という制約があるとしていたが、これは誤りだった。bin/windowsをPATHに
    追加していれば、cmd.exeのPATHEXTとは別のPowerShell自身のコマンド解決の仕組みにより、
    `ipcalc.ps1` ではなく `ipcalc` と拡張子なしで入力するだけで実行できることを実機で確認した
    （PowerShellが.ps1を実行できないのはカレントディレクトリ上のスクリプトを`.\`無しで
    実行しようとした場合の制限であり、PATHに登録済みのディレクトリには適用されない）。

.EXAMPLE
    ./scripts/update-bin.ps1

.NOTES
    Linux/Unix環境（特にRaspberry Pi等のARM機）でpwshのインストールを避けたい場合は、
    このスクリプトの代わりに scripts/update-bin.sh（bash専用、pwsh不要）を使うこと。
    通常はbootstrap.sh経由で自動的に呼ばれる。このファイルのLinux分岐と
    scripts/update-bin.sh は同じ結果になるよう設計しているが実装は別ファイルなので、
    どちらか一方を修正した場合はもう一方にも同じ修正を反映すること（2026-09-13追記）。
#>

[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
Set-Location $root

function Write-Step {
    param([string]$Message)
    Write-Host "==> $Message" -ForegroundColor Cyan
}

# PowerShell 5.1 (Windows PowerShell Desktop版) には $IsWindows が存在しない。
# Desktop版はWindows専用なので、変数が無ければWindowsとみなす。
$onWindows = $true
if (Get-Variable -Name IsWindows -ErrorAction SilentlyContinue) {
    $onWindows = $IsWindows
}

if ($onWindows) {
    $venvPythonPath = ".venv\Scripts\python.exe"
    $osSubdir = "windows"
    $shimSuffix = ".ps1"
}
else {
    $venvPythonPath = ".venv/bin/python"
    $osSubdir = "linux"
    $shimSuffix = ".sh"
}
$sharedPython = Join-Path $root $venvPythonPath

if (-not (Test-Path $sharedPython)) {
    Write-Error "$sharedPython が見つかりません。先に 'uv sync' を実行してください。"
    exit 1
}

# ------------------------------------------------------------
# 1. tools/*/pyproject.toml の [project.scripts] からコマンド名とモジュールを収集
#    (例: ipcalc = "ipcalc.cli:main" -> name=ipcalc, module=ipcalc.cli)
# ------------------------------------------------------------
Write-Step "各ツールの pyproject.toml から [project.scripts] を収集"

$commands = @{}

Get-ChildItem -Path "tools" -Directory -ErrorAction SilentlyContinue | ForEach-Object {
    $pyprojectPath = Join-Path $_.FullName "pyproject.toml"
    if (-not (Test-Path $pyprojectPath)) { return }

    $section = ""
    $toolCommands = @{}
    $ownVenv = $false
    $targetOs = $osSubdir
    # PS 5.1 の既定(Shift-JIS)で読むと、日本語コメントの次の行を取りこぼすことがある
    foreach ($line in (Get-Content $pyprojectPath -Encoding utf8)) {
        $trimmed = $line.Trim()
        if ($trimmed -match '^\[.*\]$') {
            $section = $trimmed
            continue
        }
        if ($section -eq "[tool.booyaa]") {
            if ($trimmed -match '^own-venv\s*=\s*true\b') { $ownVenv = $true }
            if ($trimmed -match '^os\s*=\s*"([^"]+)"') { $targetOs = $Matches[1] }
        }
        if ($section -eq "[project.scripts]" -and $trimmed -match '^([A-Za-z0-9_.-]+)\s*=\s*"([^"]+)"') {
            $name = $Matches[1]
            $target = $Matches[2]
            $toolCommands[$name] = ($target -split ':')[0]
        }
    }

    if ($targetOs -ne $osSubdir) { return }
    $python = if ($ownVenv) { Join-Path $_.FullName $venvPythonPath } else { $sharedPython }
    foreach ($name in $toolCommands.Keys) {
        $commands[$name] = @{ Module = $toolCommands[$name]; Python = $python }
    }
}

if ($commands.Count -eq 0) {
    Write-Warning "登録済みのツールコマンドが見つかりませんでした（tools/ 配下が空、または pyproject.toml が未整備の可能性）。"
}

# ------------------------------------------------------------
# 2. 旧方式（./bin自体がJunction/シンボリックリンク）が残っていれば削除
# ------------------------------------------------------------
$binPath = Join-Path $root "bin"

if (Test-Path $binPath) {
    $binItem = Get-Item $binPath -Force
    if ($binItem.LinkType -eq "Junction" -or $binItem.LinkType -eq "SymbolicLink") {
        Write-Warning "既存の ./bin が旧方式(.venv/Scripts へのJunction/シンボリックリンク)だったため、削除して作り直します。"
        Remove-Item $binPath -Recurse -Force
    }
}

# ------------------------------------------------------------
# 3. 実行中OSに対応する ./bin/<os> を作り直す
# ------------------------------------------------------------
Write-Step "./bin/$osSubdir を再生成 (検出したOS: $osSubdir)"

$osBinPath = Join-Path $binPath $osSubdir
if (Test-Path $osBinPath) {
    Remove-Item $osBinPath -Recurse -Force
}
New-Item -ItemType Directory -Path $osBinPath -Force | Out-Null

# ------------------------------------------------------------
# 4. コマンドごとに、venvのpythonを `-m <モジュール>` で起動する薄いシムを生成
# ------------------------------------------------------------
$generatedCount = 0

foreach ($name in $commands.Keys) {
    $module = $commands[$name].Module
    $venvPython = $commands[$name].Python

    if (-not (Test-Path $venvPython)) {
        Write-Warning "  '$name' 専用の $venvPython がありません。bootstrap を実行してください。スキップします。"
        continue
    }

    # モジュールが実際にimport可能か軽く確認する（タイプミス・未syncの検出のため）。
    # エラー内容は握りつぶさず表示する（原因調査のため）。
    # PS 5.1 では EAP=Stop のまま 2>&1 すると stderr が NativeCommandError となり停止するため、
    # この呼び出しの間だけ Continue にする（import失敗を警告として扱えるようにするため）。
    $prevErrorActionPreference = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $importError = & $venvPython -c "import importlib; importlib.import_module('$module')" 2>&1
    }
    finally {
        $ErrorActionPreference = $prevErrorActionPreference
    }
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "  '$name' (module: $module) が import できません（'uv sync' 未実施、または実装側の不備の可能性）。スキップします。"
        $importError | ForEach-Object { Write-Warning "    $_" }
        continue
    }

    $shimPath = Join-Path $osBinPath "$name$shimSuffix"

    # 重要: シムは絶対に cd / Set-Location を行わない。呼び出し元のシェルのカレントディレクトリを
    # そのまま子プロセスへ継承させることが目的（ログ出力等でユーザーが今いるディレクトリが
    # 重要になるため）。
    #
    # このプロジェクトではPyInstaller/Nuitka等によるexe化や、pip/uv由来のlauncher(.exe)生成には
    # 依存しない。venv共有のpythonインタプリタを `-m <モジュール>` で直接起動するだけである。
    if ($onWindows) {
        $shimContent = @"
#Requires -Version 5.1
`$ErrorActionPreference = "Stop"
& "$venvPython" -m $module @args
exit `$LASTEXITCODE
"@
        Set-Content -Path $shimPath -Value $shimContent -Encoding utf8 -NoNewline
    }
    else {
        $shimContent = "#!/usr/bin/env bash`nexec `"$venvPython`" -m $module `"`$@`"`n"
        Set-Content -Path $shimPath -Value $shimContent -Encoding utf8 -NoNewline
        & chmod +x $shimPath
    }

    Write-Host "  bin/$osSubdir/$(Split-Path -Leaf $shimPath) -> $venvPython -m $module"
    $generatedCount++
}

# import確認等でpythonを何度も呼んでいるため、ループ内の最後の呼び出しの終了コードが
# $LASTEXITCODE に残ったままになる。ここでリセットしておかないと、import失敗を1件でも
# 警告(スキップ)しただけで、呼び出し元(bootstrap.ps1)が「update-bin.ps1自体が失敗した」と
# 誤判定してしまう。
$LASTEXITCODE = 0

Write-Host ""
Write-Host "完了: ./bin/$osSubdir に $generatedCount / $($commands.Count) 個のコマンドシムを生成しました。" -ForegroundColor Green
Write-Host "  (python / pip / activate 等はここには含まれず、システムのPATHには影響しません)"
Write-Host ""

exit 0
