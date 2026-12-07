#!/usr/bin/env bash
# 发布新版本：scripts/release.sh 0.2.0  → 更新 VERSION、提交、打 tag v0.2.0 并推送（CI 自动构建 Release）
set -euo pipefail
cd "$(dirname "$0")/.."
V="${1:?用法: scripts/release.sh <版本号，如 0.2.0>}"
[[ "$V" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "版本号需为 X.Y.Z"; exit 1; }
[ -z "$(git status --porcelain)" ] || { echo "工作区有未提交的修改"; exit 1; }
echo "$V" > VERSION
git commit -qam "Release v$V"
git tag -a "v$V" -m "BookCam $V"
git push origin HEAD "v$V"
echo "已推送 v${V}，Release 构建：https://github.com/c4pt0r/BookCam/actions"
