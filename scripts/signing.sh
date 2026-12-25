#!/usr/bin/env bash
# 安卓安装包的固定签名：第一次跑生成一把，以后再跑只是把它接回来，不会换掉。
#
#   ./scripts/signing.sh
#
# 安卓升级时只认签名：换一把来签，装过的手机就盖不上去，只能卸载重装。所以一直用同一把，存在仓库外面
# （默认 ~/.config/famledger-signing，想换地方用 FL_SIGNING_DIR=<目录>）：
#   release.jks       密钥
#   key.properties    它的口令
#   ANDROID_SIGNING   上面两样打成一行，粘进 GitHub 的同名 Secret，发布流水线就用它签
# **这个目录要另外备份一份**：Secret 存进去就读不出来了，这份再丢，就只能换密钥、全家卸载重装。
#
# 换了电脑：把整个目录拷过来再跑一遍，本机编的包和流水线编的就是同一个签名。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIR="${FL_SIGNING_DIR:-$HOME/.config/famledger-signing}"

keytool -help >/dev/null 2>&1 || { echo "找不到 keytool，它跟着 JDK 一起装（17 就行）。" >&2; exit 1; }

umask 077
mkdir -p "$DIR"
DIR="$(cd "$DIR" && pwd)"

if [ -f "$DIR/release.jks" ] && [ -f "$DIR/key.properties" ]; then
  echo "==> 用已有的：$DIR/release.jks"
elif [ -e "$DIR/release.jks" ] || [ -e "$DIR/key.properties" ]; then
  # 只剩一半：接着生成会把另一半盖掉，那可能是唯一的一份
  echo "$DIR 里 release.jks 和 key.properties 只剩一个，先从备份里找回另一个；确定不要了就自己删掉再跑。" >&2
  exit 1
else
  PASS="$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')"
  export PASS # 走环境变量给 keytool，不出现在命令行里
  keytool -genkeypair -storetype PKCS12 -keystore "$DIR/release.jks" -alias famledger \
    -keyalg RSA -keysize 4096 -validity 36500 -dname "CN=famledger" \
    -storepass:env PASS -keypass:env PASS
  printf 'storeFile=release.jks\nstorePassword=%s\nkeyAlias=famledger\nkeyPassword=%s\n' "$PASS" "$PASS" \
    > "$DIR/key.properties"
  unset PASS
  echo "==> 生成了一把新的：$DIR/release.jks"
fi

# 本机编包：app/android 里只放两个链接（都在 .gitignore 里），密钥和口令不进仓库目录。
# 那里要是有真文件，ln 会报错停下，不去盖它
for f in release.jks key.properties; do
  [ ! -L "$ROOT/app/android/$f" ] || rm "$ROOT/app/android/$f"
  ln -s "$DIR/$f" "$ROOT/app/android/$f"
done

STOREPASS="$(sed -n 's/^storePassword=//p' "$DIR/key.properties")"
export STOREPASS
SIGNER="$(keytool -list -v -keystore "$DIR/release.jks" -storepass:env STOREPASS 2>/dev/null \
  | sed -n 's/.*SHA256: //p' | tr -d ':' | tr 'A-F' 'a-f')" || SIGNER=
unset STOREPASS
[ -n "$SIGNER" ] || { echo "打不开 $DIR/release.jks：口令和 key.properties 里的对不上。" >&2; exit 1; }

tar -C "$DIR" -cz key.properties release.jks | base64 | tr -d '\n' > "$DIR/ANDROID_SIGNING"

echo "    证书指纹：$SIGNER"
if ! grep -q "$SIGNER" "$ROOT/.github/workflows/build.yml"; then
  echo "    和 .github/workflows/build.yml 里的 SIGNER 不一样。自己 fork 的就改成上面这个；不是的话，说明拿错了密钥。"
fi
echo
echo "给 GitHub：仓库 Settings → Secrets and variables → Actions → New repository secret，"
echo "名字 ANDROID_SIGNING，内容是这个文件里的整行：$DIR/ANDROID_SIGNING"
echo "再把 $DIR 整个备份到别处。"
