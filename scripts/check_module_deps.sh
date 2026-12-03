#!/bin/bash
# 模块边界检查：确保 Core 与各模块之间的依赖方向不被破坏
#   规则 1：Core（App/AutoSign/Container/Services/Managers/Views 等）不得 import 具体模块
#   规则 2：模块之间不得互相 import
#   规则 3：模块不得直接访问 AutoSign / Container 的内部符号
set -o pipefail
cd "$(dirname "$0")/.." || exit 1

FAIL=0

MODULE_DIRS=("Gnoix/Modules/Video" "Gnoix/Modules/Novel" "Gnoix/Modules/Music")
CORE_FORBIDDEN=("Legado" "MusicPlayer" "KSPlayer" "JSVideoSpiderEngine" "NovelHomeView" "ContentSourceManager" "DetailView" "SearchView" "HistoryViewWrapper" "PlayHistoryItem" "LiveChannel" "MusicHomeView" \
  "ContentSourcesManagementView" "LiveSourcesManagementView" "TVBoxSubscriptionImportView" "VideoSurfaceCoordinator" \
  "VideoModule" "NovelModule" "MusicModule" \
  "VideoModuleRegistrar" "NovelModuleRegistrar" "MusicModuleRegistrar")

echo "== 规则 1：Core 不得引用具体模块 =="
for sym in "${CORE_FORBIDDEN[@]}"; do
  # 只统计"真实代码引用"：排除注释行与字符串字面量中的提及
  hits=$(grep -rnE "(^|[^A-Za-z0-9_])${sym}([^A-Za-z0-9_]|$)" --include=*.swift Gnoix/App Gnoix/ContentView.swift \
        Gnoix/AutoSign Gnoix/Container Gnoix/Services Gnoix/ModuleKit 2>/dev/null \
        | grep -vE "^[^:]+:[0-9]+:[[:space:]]*//" \
        | grep -vE "^[^:]+:[0-9]+:[[:space:]]*///" \
        | grep -v "LanguageDictionary" \
        | grep -v "Gnoix/App/BuiltinModules.swift" \
        | grep -vE "^[^:]+:[0-9]+:[[:space:]]*\"" || true)
  if [ -n "$hits" ]; then
    printf '❌ Core 引用了模块符号「%s」:\n' "$sym"
    echo "$hits" | sed 's/^/     /' | head -5
    FAIL=1
  fi
done

echo
# 通用兜底：任何形如 XxxModule / XxxModuleRegistrar 的具体类型都不得被 Core 引用
# （自动覆盖未来新增的模块，无需手工维护清单）
echo
echo "== 规则 1b：Core 不得引用任意具体模块类型 =="
generic_hits=$(grep -rnE "(^|[^A-Za-z0-9_])([A-Z][A-Za-z0-9]*)Module(Registrar)?\.(self|moduleID|descriptor|capabilities)" \
      --include=*.swift Gnoix/App Gnoix/ContentView.swift Gnoix/AutoSign Gnoix/Container \
      Gnoix/Services Gnoix/Core Gnoix/ModuleKit 2>/dev/null \
    | grep -v "Gnoix/App/BuiltinModules.swift" \
    | grep -vE "^[^:]+:[0-9]+:[[:space:]]*//" \
    | grep -v "LanguageDictionary" || true)
if [ -n "$generic_hits" ]; then
  echo "❌ Core 引用了具体模块类型："
  echo "$generic_hits" | sed 's/^/     /' | head -5
  FAIL=1
fi

echo "== 规则 2：模块之间不得互相 import =="
for d in "${MODULE_DIRS[@]}"; do
  other=""
  for m in "${MODULE_DIRS[@]}"; do
    [ "$m" = "$d" ] || other="${other:+$other|}$m"
  done
  hits=$(grep -rnE "import ($other)" --include=*.swift "$d" 2>/dev/null || true)
  if [ -n "$hits" ]; then
    echo "❌ $d 跨模块 import:"
    echo "$hits" | sed 's/^/     /' | head -5
    FAIL=1
  fi
done

echo
echo "== 规则 3：模块不得访问自签/容器内部 =="
hits=$(grep -rn "AutoSignManager\|GnoixContainerManager\|MinimuxerService\|SideRemoteInstallerService" \
      --include=*.swift "${MODULE_DIRS[@]}" 2>/dev/null || true)
if [ -n "$hits" ]; then
  echo "❌ 模块直接引用了自签/容器:"
  echo "$hits" | sed 's/^/     /' | head -8
  FAIL=1
fi

echo
if [ "$FAIL" -eq 0 ]; then
  echo "✅ 模块边界检查通过"
else
  echo "⚠️  存在越界依赖，请按 ModuleKit 的契约改造"
fi
exit $FAIL
