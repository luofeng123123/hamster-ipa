#!/usr/bin/env bash
# encoding: utf-8
set -e

# 输入方案构建脚本（无 GPL/LGPL 依赖）：
# 1. 从 librime 依赖包提取 OpenCC 简繁转换词典（Apache-2.0）
# 2. 拉取独立编写的基础共享配置 rime-base-shared-support（MIT）
# 3. 连同 hamster.yaml 一起打包生成 Resources/SharedSupport/SharedSupport.zip
# 4. 下载预置方案包 wanxiang-mini.zip（CC BY 4.0）至 Resources/SharedSupport/

if [[ -z "${CI_PRIMARY_REPOSITORY_PATH}" ]]; then
  CI_PRIMARY_REPOSITORY_PATH="$PWD"
fi

# 下文 .deps 等相对路径都以仓库根目录为基准。
cd "${CI_PRIMARY_REPOSITORY_PATH}"

# 下载 librime 依赖包（仅用于提取 share/opencc 词典）
rime_version=1.18.0
rime_deps_archive="rime-deps-${rime_version}-macOS-universal.tar.bz2"
rime_deps_download_url="https://github.com/rime/librime/releases/download/${rime_version}/${rime_deps_archive}"

if [ -z "${no_download}" ]; then
  rm -rf .deps && mkdir -p .deps && (
    cd .deps
    curl -fL --retry 3 -o "${rime_deps_archive}" "${rime_deps_download_url}"
    tar --bzip2 -xf "${rime_deps_archive}"
  )
else
  mkdir -p .deps
  if [ ! -d ".deps/share/opencc" ]; then
    if [ ! -f ".deps/${rime_deps_archive}" ]; then
      echo "no_download is set, but .deps/share/opencc and .deps/${rime_deps_archive} do not exist." >&2
      exit 1
    fi
    (
      cd .deps
      tar --bzip2 -xf "${rime_deps_archive}"
    )
  fi
fi

OUTPUT="${CI_PRIMARY_REPOSITORY_PATH}/.tmp"
DST_PATH="${OUTPUT}/SharedSupport"
rm -rf .plum "${OUTPUT}"
mkdir -p "${DST_PATH}/opencc"
cp -r .deps/share/opencc "${DST_PATH}"

# 拉取基础共享配置（default.yaml / key_bindings.yaml / punctuation.yaml / symbols.yaml）
shared_support_cache_dir=".deps/rime-base-shared-support"
if [ -z "${no_download}" ]; then
  rm -rf "${shared_support_cache_dir}"
  git clone --depth 1 https://github.com/imfuxiao/rime-base-shared-support.git "${shared_support_cache_dir}"
elif [ ! -d "${shared_support_cache_dir}" ]; then
  echo "no_download is set, but ${shared_support_cache_dir} does not exist." >&2
  exit 1
fi
cp "${shared_support_cache_dir}"/*.yaml "${DST_PATH}/"

# 生成 SharedSupport.zip（包含 opencc、基础共享配置与 hamster.yaml）
mkdir -p "${CI_PRIMARY_REPOSITORY_PATH}/Resources/SharedSupport"
(
  cp "${CI_PRIMARY_REPOSITORY_PATH}/Resources/SharedSupport/hamster.yaml" "${DST_PATH}"
  cd "${DST_PATH}/"
  zip -r SharedSupport.zip ./*
) && cp "${DST_PATH}/SharedSupport.zip" "${CI_PRIMARY_REPOSITORY_PATH}/Resources/SharedSupport/"

# 内置方案：改用雾凇拼音 rime-ice 的预编译方案包（词频驱动，选词即可调频记忆）。
# 注意：为避免改动 Xcode 工程对内置 zip 文件名的引用（wanxiang-mini.zip），
# 这里沿用该文件名，但实际内容是雾凇方案。默认方案 id 由 HamsterConstants 改为 rime_ice。
# 雾凇为 GPL-3.0，仅供个人自签使用。
input_scheme_name=wanxiang-mini
rime_ice_tag="2026.06.30"
rime_ice_asset="full_compiled.zip"
input_scheme_release_url="https://github.com/iDvel/rime-ice/releases/download/${rime_ice_tag}/${rime_ice_asset}"
input_scheme_cache_zip=".deps/rime-ice-full-compiled.zip"

if [ -z "${no_download}" ]; then
  rm -f "${input_scheme_cache_zip}"
  curl -fL --retry 3 -o "${input_scheme_cache_zip}" "${input_scheme_release_url}"
elif [ ! -f "${input_scheme_cache_zip}" ]; then
  echo "no_download is set, but ${input_scheme_cache_zip} does not exist." >&2
  exit 1
fi

# 解压并归一化目录结构：内置方案要求文件直接位于 zip 根目录（initSandboxUserDataDirectory
# 使用 unzipItem 直接解压，不会剥离外层目录）。若 release 包带单层外层目录则上提。
patch_work_dir="${OUTPUT}/rime-ice-builtin"
rm -rf "${patch_work_dir}"
mkdir -p "${patch_work_dir}"
(
  cd "${patch_work_dir}"
  # 此处已切换工作目录，必须用绝对路径引用仓库 .deps 下的缓存包
  unzip -q "${CI_PRIMARY_REPOSITORY_PATH}/${input_scheme_cache_zip}"
  # 去掉 __MACOSX 等垃圾
  rm -rf __MACOSX
  # 若解压后只有一个顶层目录且其中含 *.schema.yaml，则把内容上提到根目录
  top_dirs=$(find . -mindepth 1 -maxdepth 1 -type d ! -name build)
  top_files=$(find . -mindepth 1 -maxdepth 1 -type f)
  if [ -z "${top_files}" ] && [ "$(echo "${top_dirs}" | wc -l)" -eq 1 ]; then
    only_dir=$(echo "${top_dirs}" | sed 's#^\./##')
    if [ -n "$(find "./${only_dir}" -maxdepth 1 -name '*.schema.yaml' -print -quit)" ]; then
      shopt -s dotglob
      mv "./${only_dir}"/* .
      shopt -u dotglob
      rmdir "./${only_dir}"
    fi
  fi

  # 注入选择记忆脚本（lua_filter）：上屏时记下「输入码 -> 选中的词」，
  # 再次输入同一编码时把记过的词排到最前，实现「选几次就记住」。
  # 挂载方式必须是 engine/filters（lua_filter），不是 processors——
  # process_key_event 只处理按键，无法重排候选。
  mkdir -p lua
  cp "${CI_PRIMARY_REPOSITORY_PATH}/Resources/freqlearn/freq_learn.lua" lua/freq_learn.lua

  # 主翻译器的 enable_user_dict 在雾凇中默认为 true；显式写补丁确保原生调频
  # 也开启，并把 freq_learn 过滤器挂到过滤器链末尾。
  if [ -f rime_ice.custom.yaml ] && grep -q '^patch:' rime_ice.custom.yaml; then
    # 方案包已带自定义补丁：只在既有 patch 末尾追加，避免覆盖用户原有配置
    cat >> rime_ice.custom.yaml <<'YAML'
  translator/enable_user_dict: true
  engine/filters/+:
    - lua_filter@*freq_learn
YAML
  else
    cat > rime_ice.custom.yaml <<'YAML'
patch:
  translator/enable_user_dict: true
  engine/filters/+:
    - lua_filter@*freq_learn
YAML
  fi

  # 只启用雾凇方案：写 default.custom.yaml，避免默认方案列表出现其它方案或残留万象。
  cat > default.custom.yaml <<'YAML'
patch:
  schema_list:
    - schema: rime_ice
YAML

  rm -f "${CI_PRIMARY_REPOSITORY_PATH}/Resources/SharedSupport/${input_scheme_name}.zip"
  zip -qr "${CI_PRIMARY_REPOSITORY_PATH}/Resources/SharedSupport/${input_scheme_name}.zip" .
)

echo "Input schema build completed."
ls -la "${CI_PRIMARY_REPOSITORY_PATH}/Resources/SharedSupport/"
