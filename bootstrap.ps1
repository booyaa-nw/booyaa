#Requires -Version 5.1
<#
.SYNOPSIS
    booyaa プロジェクトの初回セットアップ / 再構築スクリプト。

.DESCRIPTION
    1. .python-version が示す Python が uv にインストール済みか確認
    2. .gitmodules があれば git submodule を初期化・更新
    3. uv sync --all-packages でワークスペース全体（全メンバー）の依存関係を同期
    4. scripts/update-bin.ps1 で ./bin/<windows|linux> に各ツールのコマンドシムを生成
       （.venv 配下を丸ごとJunction等で晒すと python/pip/activate等まで
       PATHに乗ってしまうため、コマンド単位の薄い転送シム方式にしている。
       Windows/Linux両対応、実行OSは自動判定される）
    5. 完了メッセージと PATH 追加方法を案内

.EXAMPLE
    ./bootstrap.ps1

.NOTES
    Linux/Unix環境（特にRaspberry Pi等のARM機）でpwshのインストールを避けたい場合は、
    このスクリプトの代わりに bootstrap.sh（bash専用、pwsh不要）を使うこと:
        bash ./bootstrap.sh
    このファイルのLinux分岐（pwshで実行した場合）と bootstrap.sh / scripts/update-bin.sh
    は同じ結果になるよう設計しているが、実装は別ファイルなので、どちらか一方を修正した
    場合はもう一方にも同じ修正を反映すること（2026-09-13、bootstrap.sh追加時に発生した
    保守上の注意点）。
#>

[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location $root

function Write-Step {
    param([string]$Message)
    Write-Host "==> $Message" -ForegroundColor Cyan
}

# ------------------------------------------------------------
# 1. .python-version の Python が uv にインストール済みか確認
# ------------------------------------------------------------
Write-Step ".python-version の確認"

if (-not (Test-Path ".python-version")) {
    Write-Error ".python-version が見つかりません。リポジトリ直下で実行してください。"
    exit 1
}

$pyVersion = (Get-Content ".python-version" -Raw).Trim()
if ([string]::IsNullOrWhiteSpace($pyVersion)) {
    Write-Error ".python-version の内容が空です。"
    exit 1
}
# .python-version はOS非依存にするため "3.14" のようにマイナーバージョンのみを指定している。
# 実際にインストールする際の推奨パッチバージョンは動作確認済みのこちらを使う。
$recommendedPyVersion = "3.14.7"
Write-Host "  要求バージョン: ${pyVersion}系 (推奨パッチバージョン: $recommendedPyVersion)"

if (-not (Get-Command uv -ErrorAction SilentlyContinue)) {
    Write-Error "uv コマンドが見つかりません。先に uv をインストールしてください: https://docs.astral.sh/uv/"
    exit 1
}

# 注意: Windows PowerShell 5.1 では $ErrorActionPreference = "Stop" の状態で
# ネイティブコマンドの stderr をリダイレクトすると (2>$null でも)、stderr の各行が
# NativeCommandError として扱われスクリプトが停止する。uv はレジストリ上の壊れた
# インタプリタ登録等で warning を stderr に出すことがあるため、この呼び出しの間だけ
# Continue に戻す。
$prevErrorActionPreference = $ErrorActionPreference
$ErrorActionPreference = "Continue"
try {
    $installedList = uv python list --only-installed 2>$null
}
finally {
    $ErrorActionPreference = $prevErrorActionPreference
}
$isInstalled = $installedList | Where-Object { $_ -match [Regex]::Escape($pyVersion) }

if (-not $isInstalled) {
    Write-Warning "Python '$pyVersion'系が uv にインストールされていません。"
    Write-Host ""
    Write-Host "  次のコマンドでインストールしてから、再度このスクリプトを実行してください:"
    Write-Host "    uv python install $recommendedPyVersion"
    Write-Host ""
    exit 1
}
Write-Host "  OK: インストール済みです。" -ForegroundColor Green

# ------------------------------------------------------------
# 2. submodule の初期化・更新
# ------------------------------------------------------------
if (Test-Path ".gitmodules") {
    Write-Step "git submodule の初期化・更新"
    git submodule update --init --recursive
    if ($LASTEXITCODE -ne 0) {
        Write-Error "git submodule update に失敗しました。"
        exit 1
    }
}
else {
    Write-Host "(.gitmodules が存在しないため submodule 更新をスキップします)"
}

# ------------------------------------------------------------
# 3. uv sync --all-packages
# ------------------------------------------------------------
# ルートの pyproject.toml は [tool.uv] package = false かつ dependencies = []
# （ワークスペースをまとめるだけの入れ物）なので、素の `uv sync` では
# 「現在のプロジェクト(ルート)の依存関係」しか同期されず、tools/* の各メンバー
# (common, ipcalc等) は一切インストールされない。ワークスペース全メンバーを
# 確実にインストールするため --all-packages を必ず付ける。
Write-Step "uv sync --all-packages (ワークスペース全メンバーの依存関係を同期)"
uv sync --all-packages
if ($LASTEXITCODE -ne 0) {
    Write-Error "uv sync --all-packages に失敗しました。"
    exit 1
}

# 個別の .venv を使うツール（pyproject.toml の [tool.booyaa] に own-venv = true）の同期。
# 実行中のOSと違うOS専用のツールは飛ばす。
$runsOnWindows = -not (Get-Variable -Name IsWindows -ErrorAction SilentlyContinue) -or $IsWindows
$currentOs = if ($runsOnWindows) { "windows" } else { "linux" }
foreach ($toolDir in (Get-ChildItem -Path "tools" -Directory)) {
    $pyprojectPath = Join-Path $toolDir.FullName "pyproject.toml"
    if (-not (Test-Path $pyprojectPath)) { continue }
    $text = Get-Content $pyprojectPath -Raw -Encoding utf8
    if ($text -notmatch '(?ms)^\[tool\.booyaa\]([^\[]*)') { continue }
    $settings = $Matches[1]
    if ($settings -notmatch '(?m)^own-venv\s*=\s*true\b') { continue }
    if ($settings -match '(?m)^os\s*=\s*"([^"]+)"' -and $Matches[1] -ne $currentOs) { continue }

    Write-Step "uv sync (専用の .venv を使うツール: $($toolDir.Name))"
    uv sync --directory $toolDir.FullName
    if ($LASTEXITCODE -ne 0) {
        # ほかのツールは使えるので、セットアップは続ける
        Write-Warning "$($toolDir.Name) の uv sync に失敗しました。このツールは使えません。"
    }
}

# ------------------------------------------------------------
# 4. ./bin にコマンドシムを生成
# ------------------------------------------------------------
Write-Step "./bin にコマンドシムを生成 (scripts/update-bin.ps1)"
& (Join-Path $root "scripts\update-bin.ps1")
if ($LASTEXITCODE -ne 0) {
    Write-Error "scripts/update-bin.ps1 に失敗しました。"
    exit 1
}

# bin配下のどちらのOSサブディレクトリをPATHに案内するかを判定
# (PowerShell 5.1のDesktop版には$IsWindowsが無い。Desktop版はWindows専用なので、
#  変数が無ければWindowsとみなす)
$onWindows = $true
if (Get-Variable -Name IsWindows -ErrorAction SilentlyContinue) {
    $onWindows = $IsWindows
}
$osSubdir = if ($onWindows) { "windows" } else { "linux" }
$binPath = Join-Path (Join-Path $root "bin") $osSubdir

# ------------------------------------------------------------
# 5. 完了メッセージ
# ------------------------------------------------------------
Write-Step "セットアップ完了"
Write-Host ""
Write-Host "  $binPath を PATH に追加してください（未追加の場合）:"
Write-Host ""
if ($onWindows) {
    Write-Host "    # 現在の PowerShell セッションのみ有効:"
    Write-Host "    `$env:PATH = `"$binPath;`$env:PATH`""
    Write-Host ""
    Write-Host "    # 恒久的に追加する場合はユーザー環境変数 PATH に以下を追加:"
    Write-Host "    $binPath"
}
else {
    Write-Host "    # 現在のシェルのみ有効:"
    Write-Host "    export PATH=`"$binPath`:`$PATH`""
    Write-Host ""
    Write-Host "    # 恒久的に追加する場合は ~/.bashrc 等に上記のexport文を追記してください。"
}
Write-Host ""
