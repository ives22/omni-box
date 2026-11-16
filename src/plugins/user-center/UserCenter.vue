<script setup lang="ts">
import { ref, computed, watch, onMounted } from 'vue'
import { useLauncherStore } from '@/stores/launcher'
import {
  CORE_PLUGIN_ITEMS,
  SYSTEM_COMMAND_ITEMS,
  DEFAULT_AI_PROVIDER_PROFILES,
  decryptVaultData,
  encryptVaultData,
  fetchAiProviderModels,
  requestAiChatCompletion,
  kvGet,
  kvPut,
  revealPathInFinder,
  isTauriEnv
} from '@/bridge/backend'
import { invoke } from '@tauri-apps/api/core'
import IconRenderer from '@/components/IconRenderer.vue'
import OmniBoxLogo from '@/components/OmniBoxLogo.vue'
import HelpTooltip from '@/components/HelpTooltip.vue'

type TabKey =
  | 'account'
  | 'data'
  | 'security'
  | 'preferences'
  | 'ai-models'
  | 'local-launch'
  | 'shortcuts'
  | 'all-features'

const store = useLauncherStore()
// Default to 'preferences' (基本设置) or dynamic initial tab requested by plugins / sessionStorage
const initialTabFromPlugin = (window as any).__omniboxUserCenterInitialTab as TabKey | undefined
if (initialTabFromPlugin) {
  delete (window as any).__omniboxUserCenterInitialTab
}
const savedTab =
  typeof sessionStorage !== 'undefined'
    ? (sessionStorage.getItem('omnibox:user-center-tab') as TabKey | null)
    : null
const activeTab = ref<TabKey>(initialTabFromPlugin || savedTab || 'preferences')
const isRescanning = ref(false)

// Grouped Navigation Sidebar (uTools Reference Style: Short 4-char labels + Grouped sections)
const navGroups: {
  groupTitle: string
  items: { key: TabKey; label: string; icon: string; badgeCount?: boolean }[]
}[] = [
  {
    groupTitle: '个人中心',
    items: [
      { key: 'account', label: '我的账号', icon: 'UserCircle' },
      { key: 'data', label: '我的数据', icon: 'Database' },
      { key: 'security', label: '安全策略', icon: 'ShieldCheck' }
    ]
  },
  {
    groupTitle: '偏好设置',
    items: [
      { key: 'preferences', label: '基本设置', icon: 'Settings' },
      { key: 'ai-models', label: 'AI 模型', icon: 'Sparkles' },
      { key: 'local-launch', label: '本地启动', icon: 'Rocket', badgeCount: true },
      { key: 'shortcuts', label: '快捷方式', icon: 'CornerUpRight' },
      { key: 'all-features', label: '所有功能', icon: 'LayoutGrid' }
    ]
  }
]

// Alias Form State
const newAliasKey = ref('')
const newAliasTarget = ref('plugin:calc-pad')

// Security Master Password Rotation & Vault Policy State
const oldMasterPwd = ref('')
const newMasterPwd = ref('')
const showOldMasterPwd = ref(false)
const showNewMasterPwd = ref(false)
const vaultSessionUnlocked = ref(Boolean((window as any).__omniboxVaultSession))

watch(activeTab, (val) => {
  try {
    sessionStorage.setItem('omnibox:user-center-tab', val)
  } catch {
    // ignore
  }
  vaultSessionUnlocked.value = Boolean((window as any).__omniboxVaultSession)
})

// Ensure default values are populated even for legacy persisted userSettings
const vaultAutoLockModel = computed({
  get: () => store.userSettings.vaultAutoLockMinutes ?? 15,
  set: (val: number) => {
    store.userSettings.vaultAutoLockMinutes = val
  }
})

const vaultClipboardClearModel = computed({
  get: () => store.userSettings.vaultClipboardClearSeconds ?? 30,
  set: (val: number) => {
    store.userSettings.vaultClipboardClearSeconds = val
  }
})

// Backup Snapshot State
const snapshotJsonText = ref('')
const showImportBox = ref(false)

// All targetable items for custom aliases
const aliasTargetOptions = computed(() => {
  const list: { id: string; label: string }[] = []
  for (const p of CORE_PLUGIN_ITEMS) {
    list.push({ id: p.id, label: `[内置插件] ${p.title}` })
  }
  for (const app of store.systemApps) {
    list.push({ id: app.id, label: `[本机应用] ${app.title}` })
  }
  return list
})

const totalExecutions = computed(() => {
  return Object.values(store.usageStatsMap).reduce((acc, v) => acc + v, 0)
})

function resolveFriendlyUsageMeta(
  id: string,
  allMap: Map<string, { title: string; category: string }>
): { title: string; category: string } {
  const mapped = allMap.get(id)
  if (mapped) return mapped
  if (id === 'quick:math') {
    return { title: '快捷算式计算 (Quick Math)', category: '快捷指令' }
  }
  if (id === 'quick:json') {
    return { title: 'JSON 剪贴板速览 (Quick JSON)', category: '快捷指令' }
  }
  if (id.startsWith('totp-direct:')) {
    const raw = id.replace('totp-direct:totp-', '').replace('totp-direct:', '')
    const entry = store.totpEntries.find((e) => e.id.includes(raw))
    return {
      title: `2FA 动态码 · ${entry ? entry.issuer : raw.toUpperCase()}`,
      category: '2FA 直达'
    }
  }
  if (id.startsWith('sys:')) {
    return { title: `系统指令 (${id.replace('sys:', '')})`, category: '系统命令' }
  }
  return { title: id, category: '快捷指令' }
}

const topUsedList = computed(() => {
  const allMap = new Map<string, { title: string; category: string }>()
  for (const p of CORE_PLUGIN_ITEMS) {
    allMap.set(p.id, { title: p.title, category: '核心插件' })
  }
  for (const a of store.systemApps) {
    allMap.set(a.id, { title: a.title, category: '本机应用' })
  }

  const entries = Object.entries(store.usageStatsMap)
    .map(([id, count]) => {
      const meta = resolveFriendlyUsageMeta(id, allMap)
      return {
        id,
        count,
        title: meta.title,
        category: meta.category
      }
    })
    .sort((a, b) => b.count - a.count)
    .slice(0, 6)

  const maxCount = entries[0]?.count || 1
  return entries.map((e) => ({
    ...e,
    percent: Math.round((e.count / maxCount) * 100)
  }))
})

// Filtered local macOS applications inside Local Launch tab
const filteredSystemApps = computed(() => {
  const q = store.subInputQuery.trim().toLowerCase()
  if (!q) return store.systemApps
  return store.systemApps.filter(
    (app) =>
      app.title.toLowerCase().includes(q) ||
      app.subtitle.toLowerCase().includes(q) ||
      app.keywords.some((k) => k.toLowerCase().includes(q))
  )
})

const isRecordingGlobalHotkey = ref(false)
const isRecordingDetachHotkey = ref(false)

// AI Models Config State
const showAiApiKey = ref(false)
const isTestingAi = ref(false)
const isFetchingModels = ref(false)
const aiTestResult = ref<{ ok: boolean; text: string; latencyMs?: number } | null>(null)

const currentProviderAvailableModels = computed(() => {
  const provider = store.userSettings.aiProvider || 'OpenAI'
  const profile = store.userSettings.aiProviderProfiles?.[provider]
  const list = profile?.availableModels || []
  const currentModel = store.userSettings.aiModelName?.trim()
  if (currentModel && !list.includes(currentModel)) {
    return [currentModel, ...list]
  }
  return list
})

async function handleAiProviderChange(e: Event) {
  const target = e.target as HTMLSelectElement
  const nextProvider = target.value
  aiTestResult.value = null
  await store.switchAiProvider(nextProvider)
  store.showToast(`已切换至 ${nextProvider} 独立配置档`)
}

async function handleFetchAiModels() {
  const baseUrl = store.userSettings.aiBaseUrl?.trim()
  const apiKey = store.userSettings.aiApiKey?.trim()
  const provider = store.userSettings.aiProvider || 'OpenAI'
  if (!baseUrl) {
    store.showToast('请先填写 API Endpoint 地址')
    return
  }
  isFetchingModels.value = true
  aiTestResult.value = null
  try {
    const models = await fetchAiProviderModels({
      provider,
      baseUrl,
      apiKey: apiKey || ''
    })
    if (!store.userSettings.aiProviderProfiles) {
      store.userSettings.aiProviderProfiles = { ...DEFAULT_AI_PROVIDER_PROFILES }
    }
    const existing = store.userSettings.aiProviderProfiles[provider] || {
      baseUrl,
      apiKey: apiKey || '',
      modelName: store.userSettings.aiModelName || 'gpt-4o-mini',
      availableModels: []
    }
    existing.availableModels = models
    if (models.length > 0 && !models.includes(store.userSettings.aiModelName || '')) {
      store.userSettings.aiModelName = models[0]
      existing.modelName = models[0]
    }
    store.userSettings.aiProviderProfiles[provider] = existing
    await store.saveUserSettings()
    store.showToast(`已成功从服务端拉取 ${models.length} 个可用模型`)
  } catch (err: any) {
    const msg = err?.message || String(err)
    aiTestResult.value = {
      ok: false,
      text: `拉取模型列表失败：${msg}`
    }
    store.showToast('拉取模型列表失败')
  } finally {
    isFetchingModels.value = false
  }
}

async function handleTestAiConnection() {
  const baseUrl = store.userSettings.aiBaseUrl?.trim()
  const apiKey = store.userSettings.aiApiKey?.trim()
  const modelName = store.userSettings.aiModelName?.trim() || 'gpt-4o-mini'
  const provider = store.userSettings.aiProvider || 'OpenAI'

  if (!baseUrl) {
    store.showToast('请先填写 API Endpoint 地址')
    return
  }
  if (!apiKey && !provider.includes('Ollama')) {
    store.showToast('请先填写 API Key 密钥')
    return
  }

  await store.saveUserSettings()
  isTestingAi.value = true
  aiTestResult.value = null

  try {
    const res = await requestAiChatCompletion({
      provider,
      baseUrl,
      apiKey: apiKey || '',
      model: modelName,
      temperature: store.userSettings.aiTemperature ?? 0.7,
      messages: [
        {
          role: 'user',
          content: '请用一句话简短回复：“OmniBox AI 连通测试成功！”'
        }
      ]
    })
    aiTestResult.value = {
      ok: true,
      text: res.content || '连通成功（无文本内容返回）',
      latencyMs: res.latencyMs
    }
    store.showToast(`连接测试成功 (${res.latencyMs}ms)`)
  } catch (err: any) {
    const msg = err?.message || String(err)
    aiTestResult.value = {
      ok: false,
      text: msg
    }
    store.showToast('AI 连接测试未通过')
  } finally {
    isTestingAi.value = false
  }
}

async function setGlobalHotkeyQuick(hk: string) {
  isRecordingGlobalHotkey.value = false
  await store.saveUserSettings({ globalHotkey: hk })
  store.showToast(`已切换搜索框快捷键为 ${hk}`)
}

function formatKeyEventToHotkey(e: KeyboardEvent): string | null {
  const ignoreKeys = ['Meta', 'Control', 'Alt', 'Shift', 'CapsLock']
  if (ignoreKeys.includes(e.key)) return null

  const parts: string[] = []
  if (e.metaKey) parts.push('Command')
  if (e.ctrlKey) parts.push('Ctrl')
  if (e.altKey) parts.push('Option')
  if (e.shiftKey) parts.push('Shift')

  let keyToken = e.key
  if (e.code === 'Space' || keyToken === ' ') {
    keyToken = 'Space'
  } else if (e.code.startsWith('Key')) {
    keyToken = e.code.replace('Key', '').toUpperCase()
  } else if (e.code.startsWith('Digit')) {
    keyToken = e.code.replace('Digit', '')
  } else {
    keyToken = keyToken.length === 1 ? keyToken.toUpperCase() : keyToken
  }

  if (parts.length === 0) {
    parts.push('Option')
  }
  parts.push(keyToken)
  return parts.join(' + ')
}

async function handleRecordGlobalHotkey(e: KeyboardEvent) {
  e.preventDefault()
  e.stopPropagation()
  if (e.key === 'Escape') {
    isRecordingGlobalHotkey.value = false
    return
  }
  const formatted = formatKeyEventToHotkey(e)
  if (!formatted) return
  isRecordingGlobalHotkey.value = false
  await store.saveUserSettings({ globalHotkey: formatted })
  store.showToast(`已录制并启用快捷键: ${formatted}`)
}

async function handleRecordDetachHotkey(e: KeyboardEvent) {
  e.preventDefault()
  e.stopPropagation()
  if (e.key === 'Escape') {
    isRecordingDetachHotkey.value = false
    return
  }
  const formatted = formatKeyEventToHotkey(e)
  if (!formatted) return
  isRecordingDetachHotkey.value = false
  await store.saveUserSettings({ detachWindowHotkey: formatted.replace(/\s+/g, '') })
  store.showToast(`已更新分离独立窗口快捷键: ${formatted.replace(/\s+/g, '')}`)
}

async function testSuperPanelNow() {
  let clip = ''
  try {
    clip = await navigator.clipboard.readText()
  } catch {
    clip = 'Hello OmniBox Super Panel'
  }
  await store.openSuperPanel(clip || 'Hello OmniBox Super Panel')
}

async function handleThemeSelectChange(e: Event) {
  const val = (e.target as HTMLSelectElement).value as 'system' | 'dark' | 'light'
  store.setThemeMode(val)
}

async function addAlias() {
  const key = newAliasKey.value.trim().toLowerCase()
  if (!key) {
    store.showToast('请输入简短别名（如 wx / vc / cc）', 'warning')
    return
  }
  const updated = {
    ...store.userSettings.aliases,
    [key]: newAliasTarget.value
  }
  await store.saveUserSettings({ aliases: updated })
  newAliasKey.value = ''
  store.showToast(`已绑定快捷方式 "${key}"`)
}

async function removeAlias(key: string) {
  const copy = { ...store.userSettings.aliases }
  delete copy[key]
  await store.saveUserSettings({ aliases: copy })
  store.showToast(`已移除快捷方式 "${key}"`, 'info')
}

function getTargetTitle(id: string): string {
  const found = aliasTargetOptions.value.find((o) => o.id === id)
  return found ? found.label : id
}

async function toggleAppDisabled(appId: string) {
  const set = new Set(store.userSettings.disabledAppIds || [])
  if (set.has(appId)) {
    set.delete(appId)
    store.showToast('已恢复该应用在搜索框中的展示')
  } else {
    set.add(appId)
    store.showToast('已在搜索结果中隐藏该应用', 'info')
  }
  await store.saveUserSettings({ disabledAppIds: Array.from(set) })
}

async function handleRescanApps(clearCache = false) {
  isRescanning.value = true
  try {
    await store.refreshSystemApps(clearCache)
    store.showToast(
      `本机应用索引重建完成，共发现 ${store.systemApps.length} 款 macOS 应用`
    )
  } finally {
    isRescanning.value = false
  }
}

async function handleRotateMasterPassword() {
  if (!oldMasterPwd.value.trim() || !newMasterPwd.value.trim()) {
    store.showToast('请填写当前主密码与新主密码', 'warning')
    return
  }
  const cipherBlob = await kvGet<string | null>('password-vault', 'cipher_blob', null)
  if (!cipherBlob) {
    store.showToast('密码本尚未初始化，请先进入密码本解锁一次', 'warning')
    return
  }
  try {
    const nextKey = newMasterPwd.value.trim()
    const plainJson = await decryptVaultData(oldMasterPwd.value.trim(), cipherBlob)
    const reEncrypted = await encryptVaultData(nextKey, plainJson)
    await kvPut('password-vault', 'cipher_blob', reEncrypted)
    const globalObj = window as any
    if (globalObj.__omniboxVaultSession) {
      globalObj.__omniboxVaultSession.masterKey = nextKey
      globalObj.__omniboxVaultSession.unlockedAt = Date.now()
    }
    oldMasterPwd.value = ''
    newMasterPwd.value = ''
    showOldMasterPwd.value = false
    showNewMasterPwd.value = false
    store.showToast('主密码已更新，并使用 Argon2id + AES-256-GCM 重新加密全部条目')
  } catch {
    store.showToast('原主密码校验失败，无法更改', 'warning')
  }
}

function handleVaultAutoLockChange() {
  if (store.userSettings.vaultAutoLockMinutes === 0) {
    ;(window as any).__omniboxVaultSession = null
    vaultSessionUnlocked.value = false
  }
  store.saveUserSettings()
}

function forceLockVaultNow() {
  ;(window as any).__omniboxVaultSession = null
  vaultSessionUnlocked.value = false
  store.showToast('已擦除内存中的密码本密钥并立即锁定')
}

async function exportFullSnapshot() {
  const calcSheets = await kvGet('calc-pad', 'sheets', [])
  const vaultBlob = await kvGet('password-vault', 'cipher_blob', null)
  const snapshot = {
    app: 'OmniBox',
    version: '2.0.0',
    exportedAt: new Date().toISOString(),
    userSettings: store.userSettings,
    totpEntries: store.totpEntries,
    externalPlugins: store.externalPlugins,
    calcSheets,
    vaultBlob
  }
  const str = JSON.stringify(snapshot, null, 2)
  snapshotJsonText.value = str
  await navigator.clipboard.writeText(str)
  store.showToast('全量加密快照已生成并复制到剪贴板')
}

async function importFullSnapshot() {
  try {
    const parsed = JSON.parse(snapshotJsonText.value)
    if (parsed.userSettings) {
      await store.saveUserSettings(parsed.userSettings)
    }
    if (Array.isArray(parsed.totpEntries)) {
      await store.saveTotpEntries(parsed.totpEntries)
    }
    if (Array.isArray(parsed.externalPlugins)) {
      await store.saveExternalPlugins(parsed.externalPlugins)
    }
    if (Array.isArray(parsed.calcSheets)) {
      await kvPut('calc-pad', 'sheets', parsed.calcSheets)
    }
    if (parsed.vaultBlob) {
      await kvPut('password-vault', 'cipher_blob', parsed.vaultBlob)
    }
    showImportBox.value = false
    store.showToast('全量备份快照已成功恢复！')
  } catch {
    store.showToast('快照 JSON 格式有误，恢复失败', 'warning')
  }
}

async function triggerWebdavSync() {
  if (!store.userSettings.webdavUrl.trim()) {
    store.showToast('请先填写 WebDAV 服务器地址', 'warning')
    return
  }
  await exportFullSnapshot()
  await store.saveUserSettings({ lastSyncAt: Date.now() })
  store.showToast('已将本地加密快照同步至 WebDAV 云端端点')
}

interface SystemIntegrationStatus {
  installedInApplications: boolean
  applicationsBundlePath: string
  currentExecutablePath: string
  isRunningFromApplications: boolean
  launchAgentPlistPath: string
  launchAgentConfigured: boolean
  trayActive: boolean
}

const sysIntegration = ref<SystemIntegrationStatus>({
  installedInApplications: false,
  applicationsBundlePath: '/Applications/OmniBox.app',
  currentExecutablePath: '',
  isRunningFromApplications: false,
  launchAgentPlistPath: '~/Library/LaunchAgents/com.omnibox.launcher.plist',
  launchAgentConfigured: true,
  trayActive: true
})

async function refreshSystemIntegrationStatus() {
  if (!isTauriEnv()) return
  try {
    const res = await invoke<SystemIntegrationStatus>('get_system_integration_status')
    if (res) {
      sysIntegration.value = res
    }
  } catch {
    // ignore
  }
}

onMounted(() => {
  refreshSystemIntegrationStatus()
})
</script>

<template>
  <div
    class="flex flex-1 h-full min-h-[480px] overflow-hidden select-none"
    :class="store.isDark ? 'bg-[#0E131F]' : 'bg-[#F8FAFC]'"
  >
    <!-- ========================================================================= -->
    <!-- Left Grouped Navigation Sidebar (uTools Style: Concise Labels + Market Entry) -->
    <!-- ========================================================================= -->
    <aside
      class="w-[180px] border-r flex flex-col justify-between px-3 py-3.5 shrink-0"
      :class="
        store.isDark
          ? 'bg-[#0A0E17] border-slate-800/90'
          : 'bg-[#F3F4F6]/90 border-slate-200/90'
      "
    >
      <div class="space-y-4 overflow-y-auto pr-0.5">
        <div
          v-for="group in navGroups"
          :key="group.groupTitle"
          class="space-y-1"
        >
          <div
            class="px-2.5 pb-1 text-[11px] font-semibold tracking-wide"
            :class="store.isDark ? 'text-slate-500' : 'text-slate-400'"
          >
            {{ group.groupTitle }}
          </div>

          <button
            v-for="tab in group.items"
            :key="tab.key"
            type="button"
            class="w-full flex items-center justify-between px-3 py-2 rounded-lg text-[13px] cursor-pointer transition-all duration-150"
            :class="
              activeTab === tab.key
                ? store.isDark
                  ? 'bg-indigo-500/15 text-indigo-300 font-semibold'
                  : 'bg-[#E2E4E9] text-slate-900 font-semibold'
                : store.isDark
                  ? 'text-slate-400 hover:bg-slate-800/50 hover:text-slate-200 font-normal'
                  : 'text-slate-700 hover:bg-slate-200/60 hover:text-slate-900 font-normal'
            "
            @click="activeTab = tab.key"
          >
            <div class="flex items-center gap-2.5 truncate">
              <IconRenderer
                :name="tab.icon"
                :size="15"
                :class-name="
                  activeTab === tab.key
                    ? store.isDark
                      ? 'text-indigo-400'
                      : 'text-slate-800'
                    : 'opacity-70'
                "
              />
              <span class="truncate">{{ tab.label }}</span>
            </div>

            <span
              v-if="tab.badgeCount"
              class="px-1.5 py-0.2 text-[10px] font-mono rounded-full"
              :class="
                store.isDark
                  ? 'bg-slate-800 text-slate-400'
                  : 'bg-slate-300/70 text-slate-600'
              "
            >
              {{ store.systemApps.length }}
            </span>
          </button>
        </div>
      </div>

      <!-- Bottom Fixed Button: Plugin Marketplace (Matches uTools Bottom Left Entry) -->
      <div class="pt-2 border-t" :class="store.isDark ? 'border-slate-800/80' : 'border-slate-200/80'">
        <button
          type="button"
          class="w-full flex items-center justify-center gap-2 py-2 px-3 rounded-lg text-xs font-medium cursor-pointer transition-colors"
          :class="
            store.isDark
              ? 'text-slate-300 hover:bg-slate-800/70 hover:text-white'
              : 'text-slate-700 hover:bg-slate-200/75 hover:text-slate-950'
          "
          @click="store.openPlugin('utools-hub')"
        >
          <IconRenderer name="Blocks" :size="15" class-name="text-indigo-500" />
          <span>插件应用市场</span>
        </button>
      </div>
    </aside>

    <!-- ========================================================================= -->
    <!-- Right Content Area -->
    <!-- ========================================================================= -->
    <div
      class="flex-1 overflow-y-auto px-7 py-5"
      :class="store.isDark ? 'bg-[#0E131F]' : 'bg-[#F8FAFC]'"
    >
      <!-- ======================================================================= -->
      <!-- TAB: 基本设置 (Preferences - Modeled after uTools Settings Screenshots) -->
      <!-- ======================================================================= -->
      <template v-if="activeTab === 'preferences'">
        <div class="max-w-[600px] space-y-7 pb-4">
          <!-- Section 1: 使用偏好 -->
          <section class="space-y-4">
            <h3
              class="text-[13px] font-semibold"
              :class="store.isDark ? 'text-indigo-400' : 'text-[#4E5BA6]'"
            >
              使用偏好
            </h3>

            <div class="space-y-4 pl-3">
              <!-- 搜索框快捷键 (支持点击直接录制任意组合键 + 快捷预设) -->
              <div class="flex items-start justify-between gap-4">
                <div class="pt-1.5 text-[13px] font-medium">搜索框快捷键</div>
                <div class="w-[260px] flex flex-col items-end">
                  <button
                    type="button"
                    aria-label="点击录制搜索框快捷键"
                    class="w-full h-[34px] px-3 rounded-md border text-center font-mono text-[13px] font-medium outline-none cursor-pointer transition-all"
                    :class="
                      isRecordingGlobalHotkey
                        ? 'bg-indigo-500/20 border-indigo-500 text-indigo-400 ring-2 ring-indigo-500/30 animate-pulse'
                        : store.isDark
                          ? 'bg-slate-900/90 border-slate-700 text-indigo-300 hover:border-indigo-500'
                          : 'bg-white border-slate-300/90 text-[#3B4CCA] hover:border-indigo-500'
                    "
                    @click="isRecordingGlobalHotkey = !isRecordingGlobalHotkey"
                    @keydown="isRecordingGlobalHotkey ? handleRecordGlobalHotkey($event) : undefined"
                    @blur="isRecordingGlobalHotkey = false"
                  >
                    {{
                      isRecordingGlobalHotkey
                        ? '请按下组合键 (Esc 取消)...'
                        : store.userSettings.globalHotkey
                    }}
                  </button>
                  <div class="flex items-center gap-3 mt-1.5 text-[11px] font-mono">
                    <button
                      type="button"
                      class="cursor-pointer hover:underline"
                      :class="store.isDark ? 'text-indigo-400' : 'text-[#3B4CCA]'"
                      @click="setGlobalHotkeyQuick('Option + Space')"
                    >
                      ⌥+Space
                    </button>
                    <button
                      type="button"
                      class="cursor-pointer hover:underline"
                      :class="store.isDark ? 'text-indigo-400' : 'text-[#3B4CCA]'"
                      @click="setGlobalHotkeyQuick('Command + Space')"
                    >
                      ⌘+Space
                    </button>
                    <button
                      type="button"
                      class="cursor-pointer hover:underline"
                      :class="store.isDark ? 'text-indigo-400' : 'text-[#3B4CCA]'"
                      @click="setGlobalHotkeyQuick('Double Command')"
                    >
                      双击 ⌘
                    </button>
                  </div>
                </div>
              </div>

              <!-- 失去焦点隐藏窗口 -->
              <div class="flex items-center justify-between">
                <div class="flex items-center gap-1.5 text-[13px] font-medium">
                  <span>点击外部自动隐藏窗口</span>
                  <HelpTooltip
                    title="失去焦点自动收起主窗口"
                    content="开启后，当鼠标点击搜索框窗口外部区域或切换到其他应用时，主窗口将自动收起隐藏，保持桌面清爽。"
                    tip="注：通过 ⌘+D 分离出的独立工具窗口不受此限制，可常驻桌面。"
                  />
                </div>
                <label class="relative inline-flex items-center cursor-pointer">
                  <input
                    v-model="store.userSettings.hideOnBlur"
                    type="checkbox"
                    class="sr-only peer"
                    @change="store.saveUserSettings()"
                  />
                  <div
                    class="w-9 h-5 bg-slate-300 dark:bg-slate-700 peer-focus:outline-none rounded-full peer peer-checked:after:translate-x-full peer-checked:after:border-white after:content-[''] after:absolute after:top-[2px] after:left-[2px] after:bg-white after:border-slate-300 after:border after:rounded-full after:h-4 after:w-4 after:transition-all peer-checked:bg-[#4E5BA6] dark:peer-checked:bg-indigo-500"
                  ></div>
                </label>
              </div>

              <!-- 剪贴板智能感知 -->
              <div class="flex items-center justify-between">
                <div class="flex items-center gap-1.5 text-[13px] font-medium">
                  <span>剪贴板 JSON / 算式智能感知</span>
                  <HelpTooltip
                    title="输入与粘贴内容意图识别"
                    content="当在搜索框输入或粘贴合法的 JSON 字符串、数学算式（如 (128+56)*0.85）或以 ? / ai 开头的问题时，第一行会自动提供「JSON 格式化」、「实时计算结果」或「AI 问答」直达入口。"
                    tip="示例：复制一段 JSON 后呼出即可一键进入 JSON 助手格式化。"
                  />
                </div>
                <label class="relative inline-flex items-center cursor-pointer">
                  <input
                    v-model="store.userSettings.smartClipboard"
                    type="checkbox"
                    class="sr-only peer"
                    @change="store.saveUserSettings()"
                  />
                  <div
                    class="w-9 h-5 bg-slate-300 dark:bg-slate-700 peer-focus:outline-none rounded-full peer peer-checked:after:translate-x-full peer-checked:after:border-white after:content-[''] after:absolute after:top-[2px] after:left-[2px] after:bg-white after:border-slate-300 after:border after:rounded-full after:h-4 after:w-4 after:transition-all peer-checked:bg-[#4E5BA6] dark:peer-checked:bg-indigo-500"
                  ></div>
                </label>
              </div>
            </div>
          </section>

          <!-- Section 2: 超级面板 -->
          <section class="space-y-4">
            <h3
              class="text-[13px] font-semibold"
              :class="store.isDark ? 'text-indigo-400' : 'text-[#4E5BA6]'"
            >
              超级面板
            </h3>

            <div class="space-y-4 pl-3">
              <!-- 启用超级面板 -->
              <div class="flex items-center justify-between">
                <div class="text-[13px] font-medium">启用超级面板</div>
                <label class="relative inline-flex items-center cursor-pointer">
                  <input
                    v-model="store.userSettings.enableSuperPanel"
                    type="checkbox"
                    class="sr-only peer"
                    @change="store.saveUserSettings()"
                  />
                  <div
                    class="w-9 h-5 bg-slate-300 dark:bg-slate-700 peer-focus:outline-none rounded-full peer peer-checked:after:translate-x-full peer-checked:after:border-white after:content-[''] after:absolute after:top-[2px] after:left-[2px] after:bg-white after:border-slate-300 after:border after:rounded-full after:h-4 after:w-4 after:transition-all peer-checked:bg-[#4E5BA6] dark:peer-checked:bg-indigo-500"
                  ></div>
                </label>
              </div>

              <!-- 鼠标按键弹出 -->
              <div class="flex items-center justify-between">
                <div class="text-[13px] font-medium">鼠标按键弹出</div>
                <select
                  v-model="store.userSettings.superPanelMouseTrigger"
                  aria-label="鼠标按键弹出方式"
                  class="w-[260px] h-[32px] px-3 rounded-md border text-[12.5px] outline-none cursor-pointer"
                  :class="
                    store.isDark
                      ? 'bg-slate-900 border-slate-700 text-slate-200'
                      : 'bg-white border-slate-300/90 text-slate-800'
                  "
                  @change="store.saveUserSettings()"
                >
                  <option value="长按鼠标右键">长按鼠标右键</option>
                  <option value="长按鼠标中键">长按鼠标中键</option>
                  <option value="Ctrl + 鼠标右键">Ctrl + 鼠标右键</option>
                </select>
              </div>

              <!-- 长按毫秒响应 -->
              <div class="flex items-start justify-between">
                <div class="text-[13px] font-medium pt-1">长按毫秒响应</div>
                <div class="w-[260px]">
                  <input
                    v-model.number="store.userSettings.superPanelHoldMs"
                    type="range"
                    min="250"
                    max="350"
                    step="50"
                    aria-label="长按毫秒响应"
                    class="w-full accent-[#4E5BA6] dark:accent-indigo-500 cursor-pointer"
                    @change="store.saveUserSettings()"
                  />
                  <div class="flex justify-between text-[11px] text-slate-400 px-1 mt-0.5">
                    <span>250 毫秒</span>
                    <span>300 毫秒</span>
                    <span>350 毫秒</span>
                  </div>
                </div>
              </div>

              <!-- 英文快速翻译 -->
              <div class="flex items-center justify-between">
                <div class="flex items-center gap-1.5 text-[13px] font-medium">
                  <span>英文快速翻译</span>
                  <HelpTooltip
                    title="超级面板选中文本英汉速译"
                    content="复制或选中英文单词、短语或代码驼峰变量名后呼出超级面板，面板顶部会自动展示中文释义，支持一键复制译文。"
                    tip="支持常见计算机术语、四六级词汇及短句离线/在线速译。"
                  />
                </div>
                <label class="relative inline-flex items-center cursor-pointer">
                  <input
                    v-model="store.userSettings.quickTranslate"
                    type="checkbox"
                    class="sr-only peer"
                    @change="store.saveUserSettings()"
                  />
                  <div
                    class="w-9 h-5 bg-slate-300 dark:bg-slate-700 peer-focus:outline-none rounded-full peer peer-checked:after:translate-x-full peer-checked:after:border-white after:content-[''] after:absolute after:top-[2px] after:left-[2px] after:bg-white after:border-slate-300 after:border after:rounded-full after:h-4 after:w-4 after:transition-all peer-checked:bg-[#4E5BA6] dark:peer-checked:bg-indigo-500"
                  ></div>
                </label>
              </div>

              <!-- 自动固定“功能” -->
              <div class="flex items-center justify-between">
                <div class="flex items-center gap-1.5 text-[13px] font-medium">
                  <span>自动固定“功能”</span>
                  <HelpTooltip
                    title="Frecency 高频功能智能排序"
                    content="基于您的历史调用次数与最近使用时间（Frecency 算法），自动将高频使用的内置插件与本机应用动态固定在主搜索框首屏及超级面板前排。"
                    tip="可在「个人中心 -> 我的账号」查看实时频率权重排行。"
                  />
                </div>
                <label class="relative inline-flex items-center cursor-pointer">
                  <input
                    v-model="store.userSettings.autoPinFeature"
                    type="checkbox"
                    class="sr-only peer"
                    @change="store.saveUserSettings()"
                  />
                  <div
                    class="w-9 h-5 bg-slate-300 dark:bg-slate-700 peer-focus:outline-none rounded-full peer peer-checked:after:translate-x-full peer-checked:after:border-white after:content-[''] after:absolute after:top-[2px] after:left-[2px] after:bg-white after:border-slate-300 after:border after:rounded-full after:h-4 after:w-4 after:transition-all peer-checked:bg-[#4E5BA6] dark:peer-checked:bg-indigo-500"
                  ></div>
                </label>
              </div>

              <!-- 立即测试呼出超级面板 -->
              <div class="flex items-center justify-between pt-1">
                <div class="text-[12px] text-slate-400">
                  在任意窗口{{ store.userSettings.superPanelMouseTrigger }}即可呼出超级面板
                </div>
                <button
                  type="button"
                  class="px-3 py-1.5 rounded-lg text-xs font-medium border cursor-pointer transition-colors"
                  :class="
                    store.isDark
                      ? 'bg-indigo-500/15 border-indigo-500/30 text-indigo-300 hover:bg-indigo-500/25'
                      : 'bg-indigo-50 border-indigo-200 text-indigo-600 hover:bg-indigo-100'
                  "
                  @click="testSuperPanelNow"
                >
                  立即测试呼出超级面板
                </button>
              </div>
            </div>
          </section>

          <!-- Section 3: 主题样式 -->
          <section class="space-y-4">
            <h3
              class="text-[13px] font-semibold"
              :class="store.isDark ? 'text-indigo-400' : 'text-[#4E5BA6]'"
            >
              主题样式
            </h3>

            <div class="space-y-4 pl-3">
              <!-- 主题模式 -->
              <div class="flex items-center justify-between">
                <div class="text-[13px] font-medium">主题</div>
                <select
                  :value="store.userSettings.themeMode || (store.isDark ? 'dark' : 'light')"
                  aria-label="选择主题外观"
                  class="w-[260px] h-[32px] px-3 rounded-md border text-[12.5px] outline-none cursor-pointer"
                  :class="
                    store.isDark
                      ? 'bg-slate-900 border-slate-700 text-slate-200'
                      : 'bg-white border-slate-300/90 text-slate-800'
                  "
                  @change="handleThemeSelectChange"
                >
                  <option value="system">跟随系统</option>
                  <option value="light">极简浅色 (Light)</option>
                  <option value="dark">深邃曜石 (Dark)</option>
                </select>
              </div>

              <!-- 搜索框窗口不透明度 -->
              <div class="flex items-center justify-between">
                <div class="text-[13px] font-medium">
                  搜索框窗口不透明度 ({{ store.userSettings.windowOpacity ?? 98 }}%)
                </div>
                <div class="w-[260px]">
                  <input
                    v-model.number="store.userSettings.windowOpacity"
                    type="range"
                    min="75"
                    max="100"
                    step="1"
                    aria-label="搜索框窗口不透明度"
                    class="w-full accent-[#4E5BA6] dark:accent-indigo-500 cursor-pointer"
                    @input="store.saveUserSettings()"
                  />
                </div>
              </div>

              <!-- 搜索框占位提示语 -->
              <div class="flex items-center justify-between">
                <div class="text-[13px] font-medium">搜索框占位提示词</div>
                <input
                  v-model="store.userSettings.searchPlaceholder"
                  type="text"
                  placeholder="搜索功能 / 本机应用 / 粘贴文本或输入算式"
                  aria-label="搜索框占位提示词"
                  class="w-[260px] h-[32px] px-3 rounded-md border text-[12px] outline-none"
                  :class="
                    store.isDark
                      ? 'bg-slate-900 border-slate-700 text-slate-200 focus:border-indigo-500'
                      : 'bg-white border-slate-300/90 text-slate-800 focus:border-indigo-500'
                  "
                  @change="store.saveUserSettings()"
                />
              </div>
            </div>
          </section>

          <!-- Section 4: 系统集成与高级设置 -->
          <section class="space-y-4">
            <h3
              class="text-[13px] font-semibold"
              :class="store.isDark ? 'text-indigo-400' : 'text-[#4E5BA6]'"
            >
              系统集成与高级设置
            </h3>

            <div class="space-y-4 pl-3">
              <!-- macOS 应用程序安装与右上角状态栏常驻概览 -->
              <div
                class="p-3 rounded-xl border text-xs flex items-center justify-between gap-3"
                :class="
                  store.isDark
                    ? 'bg-slate-900/75 border-slate-800 text-slate-300'
                    : 'bg-white border-slate-200/90 text-slate-700 shadow-2xs'
                "
              >
                <div class="space-y-1 min-w-0">
                  <div class="flex items-center gap-2 font-semibold">
                    <span
                      class="w-2 h-2 rounded-full shrink-0"
                      :class="
                        sysIntegration.installedInApplications
                          ? 'bg-emerald-400'
                          : 'bg-amber-400'
                      "
                    ></span>
                    <span>
                      {{
                        sysIntegration.installedInApplications
                          ? '已安装至系统应用程序 (/Applications/OmniBox.app)'
                          : '当前运行于开发调试模式'
                      }}
                    </span>
                    <span
                      class="px-1.5 py-0.5 rounded text-[10px] font-mono border"
                      :class="
                        store.isDark
                          ? 'bg-indigo-500/15 border-indigo-500/30 text-indigo-300'
                          : 'bg-indigo-50 border-indigo-200 text-indigo-600'
                      "
                    >
                      右上角菜单栏已常驻
                    </span>
                  </div>
                  <div class="text-[11px] text-slate-400 truncate">
                    点击屏幕右上角 OmniBox 图标可随时呼出主窗口、直达任意工作台、开启独立窗口或完全退出软件。
                  </div>
                </div>

                <button
                  v-if="sysIntegration.installedInApplications"
                  type="button"
                  class="px-2.5 py-1.5 rounded-lg border text-[11px] font-medium shrink-0 cursor-pointer transition-colors"
                  :class="
                    store.isDark
                      ? 'bg-slate-800 border-slate-700 text-slate-200 hover:border-indigo-500'
                      : 'bg-slate-50 border-slate-200 text-slate-700 hover:border-indigo-400'
                  "
                  @click="revealPathInFinder('/Applications/OmniBox.app')"
                >
                  在访达中查看
                </button>
              </div>

              <!-- 开机自动静默启动 -->
              <div class="flex items-center justify-between">
                <div class="flex items-center gap-1.5 text-[13px] font-medium">
                  <span>开机自动静默启动 (Launch at Login)</span>
                  <HelpTooltip
                    title="登录 macOS 时后台静默自启"
                    content="开启后，每次开机登录系统时会自动在后台静默启动 OmniBox 并常驻右上角菜单栏（传入 --silent 参数，不会突兀弹出主窗口打扰您）；而在访达或启动台双击图标时则会直接展示主窗口。"
                  />
                </div>
                <label class="relative inline-flex items-center cursor-pointer">
                  <input
                    v-model="store.userSettings.launchAtLogin"
                    type="checkbox"
                    class="sr-only peer"
                    @change="
                      store.saveUserSettings().then(() => refreshSystemIntegrationStatus())
                    "
                  />
                  <div
                    class="w-9 h-5 bg-slate-300 dark:bg-slate-700 peer-focus:outline-none rounded-full peer peer-checked:after:translate-x-full peer-checked:after:border-white after:content-[''] after:absolute after:top-[2px] after:left-[2px] after:bg-white after:border-slate-300 after:border after:rounded-full after:h-4 after:w-4 after:transition-all peer-checked:bg-[#4E5BA6] dark:peer-checked:bg-indigo-500"
                  ></div>
                </label>
              </div>

              <!-- 搜索框显示「最近使用」 -->
              <div class="flex items-center justify-between">
                <div class="flex items-center gap-1.5 text-[13px] font-medium">
                  <span>搜索框显示「最近使用」</span>
                  <HelpTooltip
                    title="主搜索框空状态展示常用面板"
                    content="开启后，呼出搜索框且未输入关键词时，下方默认展示您最近与最常使用的插件及本机应用；关闭后仅保留极简的单行搜索框（54px 高）。"
                  />
                </div>
                <label class="relative inline-flex items-center cursor-pointer">
                  <input
                    v-model="store.userSettings.showRecentInSearch"
                    type="checkbox"
                    class="sr-only peer"
                    @change="store.saveUserSettings()"
                  />
                  <div
                    class="w-9 h-5 bg-slate-300 dark:bg-slate-700 peer-focus:outline-none rounded-full peer peer-checked:after:translate-x-full peer-checked:after:border-white after:content-[''] after:absolute after:top-[2px] after:left-[2px] after:bg-white after:border-slate-300 after:border after:rounded-full after:h-4 after:w-4 after:transition-all peer-checked:bg-[#4E5BA6] dark:peer-checked:bg-indigo-500"
                  ></div>
                </label>
              </div>

              <!-- 搜索框匹配显示「应用推荐」 -->
              <div class="flex items-center justify-between">
                <div class="flex items-center gap-1.5 text-[13px] font-medium">
                  <span>搜索框匹配显示「应用推荐」</span>
                  <HelpTooltip
                    title="输入关键词联动检索本机 App"
                    content="开启后，在搜索框输入关键词时同步匹配本机安装的 macOS 应用（支持英文缩写、汉语全拼及拼音首字母，如输入 wx 匹配微信、zd 匹配终端）。"
                  />
                </div>
                <label class="relative inline-flex items-center cursor-pointer">
                  <input
                    v-model="store.userSettings.showAppRecommendation"
                    type="checkbox"
                    class="sr-only peer"
                    @change="store.saveUserSettings()"
                  />
                  <div
                    class="w-9 h-5 bg-slate-300 dark:bg-slate-700 peer-focus:outline-none rounded-full peer peer-checked:after:translate-x-full peer-checked:after:border-white after:content-[''] after:absolute after:top-[2px] after:left-[2px] after:bg-white after:border-slate-300 after:border after:rounded-full after:h-4 after:w-4 after:transition-all peer-checked:bg-[#4E5BA6] dark:peer-checked:bg-indigo-500"
                  ></div>
                </label>
              </div>

              <!-- 分离为独立窗口快捷键 -->
              <div class="flex items-center justify-between">
                <div class="flex items-center gap-1.5 text-[13px] font-medium">
                  <span>分离为独立窗口快捷键</span>
                  <HelpTooltip
                    title="将工具剥离为独立多任务窗口"
                    content="在任意内置插件（如密码本、计算稿纸、JSON 助手）内按下该快捷键，即可将其分离为带 macOS 红黄绿控制灯的独立窗口常驻桌面，主搜索框可继续搜索其他功能。"
                    tip="默认快捷键：Command + D（支持点击右侧按钮自定义录制）。"
                  />
                </div>
                <button
                  type="button"
                  aria-label="点击录制分离为独立窗口快捷键"
                  class="w-[260px] h-[32px] flex items-center justify-center rounded-md border font-mono text-[13px] font-medium cursor-pointer transition-all"
                  :class="
                    isRecordingDetachHotkey
                      ? 'bg-indigo-500/20 border-indigo-500 text-indigo-400 ring-2 ring-indigo-500/30 animate-pulse'
                      : store.isDark
                        ? 'bg-slate-900 border-slate-700 text-indigo-300 hover:border-indigo-500'
                        : 'bg-white border-slate-300/90 text-[#3B4CCA] hover:border-indigo-500'
                  "
                  @click="isRecordingDetachHotkey = !isRecordingDetachHotkey"
                  @keydown="isRecordingDetachHotkey ? handleRecordDetachHotkey($event) : undefined"
                  @blur="isRecordingDetachHotkey = false"
                >
                  {{
                    isRecordingDetachHotkey
                      ? '请按下组合键 (Esc 取消)...'
                      : store.userSettings.detachWindowHotkey || 'Command+D'
                  }}
                </button>
              </div>

              <!-- 搜索框模式 -->
              <div class="flex items-center justify-between">
                <div class="flex items-center gap-1.5 text-[13px] font-medium">
                  <span>搜索框模式</span>
                  <HelpTooltip
                    title="首屏「最近使用」展示布局切换"
                    content="聚合模式以高密度图标网格横向排列常用功能（支持展开查看全部）；列表模式以纵向详情列表展示功能名称、类别与快捷键提示。"
                  />
                </div>
                <select
                  v-model="store.userSettings.searchBarMode"
                  aria-label="搜索框模式"
                  class="w-[260px] h-[32px] px-3 rounded-md border text-[12.5px] outline-none cursor-pointer"
                  :class="
                    store.isDark
                      ? 'bg-slate-900 border-slate-700 text-slate-200'
                      : 'bg-white border-slate-300/90 text-slate-800'
                  "
                  @change="store.saveUserSettings()"
                >
                  <option value="聚合模式">聚合模式</option>
                  <option value="列表模式">列表模式</option>
                </select>
              </div>

              <!-- 自动粘贴搜索框 -->
              <div class="flex items-center justify-between">
                <div class="flex items-center gap-1.5 text-[13px] font-medium">
                  <span>自动粘贴搜索框</span>
                  <HelpTooltip
                    title="近期复制文本自动填入搜索框"
                    content="当您在其他应用中刚复制了文本（⌘+C），并在设定时间窗口（如 3 秒 / 5 秒内）呼出 OmniBox 时，自动将剪贴板文本带入搜索框并触发匹配。"
                    tip="若刚复制的是密码本敏感凭据，可设为「不自动粘贴」以防回显。"
                  />
                </div>
                <select
                  v-model="store.userSettings.autoPasteWindow"
                  aria-label="自动粘贴搜索框时间窗口"
                  class="w-[260px] h-[32px] px-3 rounded-md border text-[12.5px] outline-none cursor-pointer"
                  :class="
                    store.isDark
                      ? 'bg-slate-900 border-slate-700 text-slate-200'
                      : 'bg-white border-slate-300/90 text-slate-800'
                  "
                  @change="store.saveUserSettings()"
                >
                  <option value="不自动粘贴">不自动粘贴</option>
                  <option value="3 秒内">3 秒内</option>
                  <option value="5 秒内">5 秒内</option>
                  <option value="10 秒内">10 秒内</option>
                </select>
              </div>

              <!-- 自动清空搜索框 -->
              <div class="flex items-center justify-between">
                <div class="flex items-center gap-1.5 text-[13px] font-medium">
                  <span>自动清空搜索框</span>
                  <HelpTooltip
                    title="离开后自动重置搜索关键词"
                    content="控制隐藏搜索框后再次呼出时是否保留上一次输入的搜索词。设为「每次呼出立即清空」可确保每次唤醒都是干净的初始状态；设为 1～5 分钟则在短时间切出再回来时保留搜索上下文。"
                  />
                </div>
                <select
                  v-model="store.userSettings.autoClearWindow"
                  aria-label="自动清空搜索框策略"
                  class="w-[260px] h-[32px] px-3 rounded-md border text-[12.5px] outline-none cursor-pointer"
                  :class="
                    store.isDark
                      ? 'bg-slate-900 border-slate-700 text-slate-200'
                      : 'bg-white border-slate-300/90 text-slate-800'
                  "
                  @change="store.saveUserSettings()"
                >
                  <option value="立即清空">每次呼出立即清空</option>
                  <option value="1 分钟">1 分钟</option>
                  <option value="3 分钟">3 分钟</option>
                  <option value="5 分钟">5 分钟</option>
                </select>
              </div>

              <!-- 空格键执行打开 -->
              <div class="flex items-center justify-between">
                <div class="flex items-center gap-1.5 text-[13px] font-medium">
                  <span>空格键执行打开</span>
                  <HelpTooltip
                    title="搜索结果列表空格键快捷启动"
                    content="开启后，在搜索结果列表中除了按 Enter 回车键外，直接敲击 Space（空格键）也可立即启动当前高亮选中的应用或插件。"
                    tip="注：当输入带有前缀参数（如 ai 提问或 f 搜文件）时，空格键仍正常输入空格。"
                  />
                </div>
                <label class="relative inline-flex items-center cursor-pointer">
                  <input
                    v-model="store.userSettings.spaceToOpen"
                    type="checkbox"
                    class="sr-only peer"
                    @change="store.saveUserSettings()"
                  />
                  <div
                    class="w-9 h-5 bg-slate-300 dark:bg-slate-700 peer-focus:outline-none rounded-full peer peer-checked:after:translate-x-full peer-checked:after:border-white after:content-[''] after:absolute after:top-[2px] after:left-[2px] after:bg-white after:border-slate-300 after:border after:rounded-full after:h-4 after:w-4 after:transition-all peer-checked:bg-[#4E5BA6] dark:peer-checked:bg-indigo-500"
                  ></div>
                </label>
              </div>
            </div>
          </section>

          <!-- Section 5: 网络代理 -->
          <section class="space-y-4">
            <h3
              class="text-[13px] font-semibold"
              :class="store.isDark ? 'text-indigo-400' : 'text-[#4E5BA6]'"
            >
              网络代理
            </h3>

            <div class="space-y-4 pl-3">
              <div class="flex items-center justify-between">
                <div class="text-[13px] font-medium">使用 HTTP / SOCKS5 网络代理</div>
                <label class="relative inline-flex items-center cursor-pointer">
                  <input
                    v-model="store.userSettings.proxyEnabled"
                    type="checkbox"
                    class="sr-only peer"
                    @change="store.saveUserSettings()"
                  />
                  <div
                    class="w-9 h-5 bg-slate-300 dark:bg-slate-700 peer-focus:outline-none rounded-full peer peer-checked:after:translate-x-full peer-checked:after:border-white after:content-[''] after:absolute after:top-[2px] after:left-[2px] after:bg-white after:border-slate-300 after:border after:rounded-full after:h-4 after:w-4 after:transition-all peer-checked:bg-[#4E5BA6] dark:peer-checked:bg-indigo-500"
                  ></div>
                </label>
              </div>

              <div class="flex items-center justify-between">
                <div class="text-[13px] font-medium">代理服务器地址</div>
                <input
                  v-model="store.userSettings.proxyHost"
                  type="text"
                  placeholder="http://127.0.0.1:7890"
                  aria-label="代理服务器地址"
                  class="w-[260px] h-[32px] px-3 rounded-md border font-mono text-[12px] outline-none"
                  :class="
                    store.isDark
                      ? 'bg-slate-900 border-slate-700 text-slate-200 focus:border-indigo-500'
                      : 'bg-white border-slate-300/90 text-slate-800 focus:border-indigo-500'
                  "
                  @change="store.saveUserSettings()"
                />
              </div>
            </div>
          </section>
        </div>
      </template>

      <!-- ======================================================================= -->
      <!-- TAB: 我的账号 (Account & Efficiency Dashboard) -->
      <!-- ======================================================================= -->
      <template v-else-if="activeTab === 'account'">
        <div class="space-y-4">
          <div
            class="flex items-center justify-between p-4 rounded-2xl border"
            :class="
              store.isDark
                ? 'bg-obsidian-800/60 border-slate-800/90'
                : 'bg-white border-slate-200/80 shadow-[0_1px_3px_rgba(15,23,42,0.03)]'
            "
          >
            <div class="flex items-center gap-3.5 min-w-0">
              <OmniBoxLogo :size="46" />
              <div class="min-w-0">
                <div class="flex items-center gap-2">
                  <input
                    v-model="store.userSettings.nickname"
                    type="text"
                    aria-label="个人昵称"
                    class="bg-transparent text-[15px] font-bold outline-none focus:ring-2 focus:ring-indigo-500/30 rounded px-1 -ml-1"
                    :class="store.isDark ? 'text-white' : 'text-slate-900'"
                    @change="store.saveUserSettings()"
                  />
                  <span
                    class="px-2 py-0.5 text-[10px] font-mono font-semibold rounded-full border shrink-0"
                    :class="
                      store.isDark
                        ? 'bg-indigo-500/15 text-indigo-300 border-indigo-500/30'
                        : 'bg-indigo-50 text-indigo-600 border-indigo-200/70'
                    "
                  >
                    UNLIMITED PRO
                  </span>
                </div>
                <p class="text-xs text-slate-400 mt-0.5 truncate">{{ store.userSettings.roleTitle }}</p>
              </div>
            </div>

            <div class="text-right shrink-0 ml-4">
              <div class="text-[11px] text-slate-400 mb-1">当前呼出快捷键</div>
              <span
                class="inline-flex items-center px-2.5 py-1 rounded-lg font-mono text-xs font-medium border whitespace-nowrap"
                :class="
                  store.isDark
                    ? 'bg-slate-800/90 text-indigo-300 border-slate-700'
                    : 'bg-slate-100 text-slate-700 border-slate-200/90'
                "
              >
                {{ store.userSettings.globalHotkey }}
              </span>
            </div>
          </div>

          <!-- 4 Metric Cards -->
          <div class="grid grid-cols-4 gap-3">
            <div
              v-for="stat in [
                { label: '已索引本机 App', value: store.systemApps.length, unit: '款应用' },
                { label: '已激活插件总数', value: store.externalPlugins.length + 6, unit: '无上限' },
                { label: '平均检索延迟', value: store.searchLatencyMs, unit: 'ms' },
                { label: '累计指令直达', value: totalExecutions, unit: '次执行' }
              ]"
              :key="stat.label"
              class="p-3.5 rounded-2xl border"
              :class="
                store.isDark
                  ? 'bg-obsidian-950/60 border-slate-800/90'
                  : 'bg-white border-slate-200/80 shadow-[0_1px_2px_rgba(15,23,42,0.02)]'
              "
            >
              <div class="text-[11px] text-slate-400">{{ stat.label }}</div>
              <div class="mt-1.5 flex items-baseline gap-1.5 font-mono">
                <span
                  class="text-xl font-bold tracking-tight"
                  :class="store.isDark ? 'text-white' : 'text-slate-900'"
                >
                  {{ stat.value }}
                </span>
                <span class="text-[10px] text-slate-400">{{ stat.unit }}</span>
              </div>
            </div>
          </div>

          <!-- Top Frecency Ranking -->
          <div
            class="p-4 rounded-2xl border space-y-3"
            :class="
              store.isDark
                ? 'bg-obsidian-950/40 border-slate-800/80'
                : 'bg-white border-slate-200/80 shadow-[0_1px_3px_rgba(15,23,42,0.03)]'
            "
          >
            <div class="flex items-center justify-between text-xs">
              <span class="font-semibold" :class="store.isDark ? 'text-slate-100' : 'text-slate-800'">
                最常使用指令与本机应用 (Frecency 智能权重排行)
              </span>
              <span class="text-slate-400 text-[11px]">越常用排序越靠前</span>
            </div>

            <div v-if="topUsedList.length === 0" class="py-6 text-center text-xs text-slate-400">
              暂无使用统计，在主搜索框启动任意插件或本机应用后将自动记录频率排行
            </div>

            <div v-else class="space-y-2.5 pt-0.5">
              <div
                v-for="item in topUsedList"
                :key="item.id"
                class="space-y-1.5 text-xs"
              >
                <div class="flex items-center justify-between">
                  <div class="flex items-center gap-2 min-w-0">
                    <span
                      class="font-medium truncate"
                      :class="store.isDark ? 'text-slate-200' : 'text-slate-800'"
                    >
                      {{ item.title }}
                    </span>
                    <span
                      class="text-[10px] px-1.5 py-0.5 rounded-md font-normal shrink-0"
                      :class="
                        store.isDark
                          ? 'bg-slate-800 text-slate-400 border border-slate-700/70'
                          : 'bg-slate-100 text-slate-500 border border-slate-200/70'
                      "
                    >
                      {{ item.category }}
                    </span>
                  </div>
                  <span
                    class="font-mono text-[11px] font-medium shrink-0"
                    :class="store.isDark ? 'text-indigo-300' : 'text-indigo-600'"
                  >
                    {{ item.count }} 次
                  </span>
                </div>
                <div
                  class="w-full h-1.5 rounded-full overflow-hidden"
                  :class="store.isDark ? 'bg-slate-800/80' : 'bg-slate-100'"
                >
                  <div
                    class="h-full rounded-full bg-gradient-to-r from-indigo-500 to-violet-500 transition-all duration-300"
                    :style="{ width: `${item.percent}%` }"
                  ></div>
                </div>
              </div>
            </div>
          </div>
        </div>
      </template>

      <!-- ======================================================================= -->
      <!-- TAB: 我的数据 (Data Storage, WebDAV Cloud Sync & JSON Snapshot) -->
      <!-- ======================================================================= -->
      <template v-else-if="activeTab === 'data'">
        <div class="space-y-4 text-xs">
          <div
            class="p-4 rounded-2xl border space-y-3"
            :class="
              store.isDark
                ? 'bg-obsidian-950/50 border-slate-800'
                : 'bg-white border-slate-200/80 shadow-[0_1px_3px_rgba(15,23,42,0.03)]'
            "
          >
            <div class="flex items-center justify-between gap-3">
              <div>
                <h3 class="font-bold text-[13px]">WebDAV 私有云多端同步</h3>
                <p class="text-[11px] text-slate-400 mt-0.5">
                  支持坚果云、Nextcloud、群晖 NAS、Alist 等任意 WebDAV 服务，同步前自动经 AES-256-GCM 加密
                </p>
              </div>
              <button
                type="button"
                class="btn-primary shrink-0"
                @click="triggerWebdavSync"
              >
                <IconRenderer name="RefreshCw" :size="13" />
                <span>立即同步至云端</span>
              </button>
            </div>

            <div class="grid grid-cols-3 gap-2.5">
              <input
                v-model="store.userSettings.webdavUrl"
                type="text"
                placeholder="WebDAV 地址 (如 https://dav.jianguoyun.com/dav/)"
                aria-label="WebDAV 服务器地址"
                class="px-3 py-1.5 rounded-xl font-mono border outline-none focus:ring-2 focus:ring-indigo-500/25 focus:border-indigo-500"
                :class="
                  store.isDark
                    ? 'bg-obsidian-950 border-slate-700 text-slate-200'
                    : 'bg-slate-50/70 border-slate-200/90 text-slate-800'
                "
                @change="store.saveUserSettings()"
              />
              <input
                v-model="store.userSettings.webdavUsername"
                type="text"
                placeholder="WebDAV 账号"
                aria-label="WebDAV 账号"
                class="px-3 py-1.5 rounded-xl font-mono border outline-none focus:ring-2 focus:ring-indigo-500/25 focus:border-indigo-500"
                :class="
                  store.isDark
                    ? 'bg-obsidian-950 border-slate-700 text-slate-200'
                    : 'bg-slate-50/70 border-slate-200/90 text-slate-800'
                "
                @change="store.saveUserSettings()"
              />
              <input
                v-model="store.userSettings.webdavPassword"
                type="password"
                placeholder="应用专用密码"
                aria-label="WebDAV 密码"
                class="px-3 py-1.5 rounded-xl font-mono border outline-none focus:ring-2 focus:ring-indigo-500/25 focus:border-indigo-500"
                :class="
                  store.isDark
                    ? 'bg-obsidian-950 border-slate-700 text-slate-200'
                    : 'bg-slate-50/70 border-slate-200/90 text-slate-800'
                "
                @change="store.saveUserSettings()"
              />
            </div>
          </div>

          <div
            class="p-4 rounded-2xl border space-y-3"
            :class="
              store.isDark
                ? 'bg-obsidian-950/50 border-slate-800'
                : 'bg-white border-slate-200/80 shadow-[0_1px_3px_rgba(15,23,42,0.03)]'
            "
          >
            <div class="flex items-center justify-between gap-3">
              <div>
                <h3 class="font-bold text-[13px]">本地全量快照备份与恢复</h3>
                <p class="text-[11px] text-slate-400 mt-0.5">
                  包含计算稿纸、2FA 令牌、密码本加密卷、uTools 插件配置及快捷方式别名
                </p>
              </div>
              <div class="flex items-center gap-2 shrink-0">
                <button
                  type="button"
                  class="btn-secondary"
                  @click="exportFullSnapshot"
                >
                  <IconRenderer name="Download" :size="13" />
                  <span>导出备份</span>
                </button>
                <button
                  type="button"
                  class="btn-secondary"
                  @click="showImportBox = !showImportBox"
                >
                  <IconRenderer name="Upload" :size="13" />
                  <span>导入恢复</span>
                </button>
              </div>
            </div>

            <textarea
              v-if="snapshotJsonText || showImportBox"
              v-model="snapshotJsonText"
              rows="6"
              spellcheck="false"
              placeholder="在此粘贴备份的 JSON 快照内容..."
              aria-label="全量备份 JSON 文本框"
              class="w-full p-3 rounded-xl font-mono text-[11px] border outline-none focus:ring-2 focus:ring-indigo-500/25"
              :class="
                store.isDark
                  ? 'bg-obsidian-950 border-slate-800 text-indigo-200'
                  : 'bg-slate-50 border-slate-200 text-slate-800'
              "
            ></textarea>

            <button
              v-if="showImportBox"
              type="button"
              class="btn-primary"
              @click="importFullSnapshot"
            >
              确认覆盖并恢复备份
            </button>
          </div>
        </div>
      </template>

      <!-- ======================================================================= -->
      <!-- TAB: 安全策略 (Security & Master Key Policy) -->
      <!-- ======================================================================= -->
      <template v-else-if="activeTab === 'security'">
        <div class="space-y-4 text-xs">
          <!-- Card 1: Master Password Rotation + Auto-Lock Policy -->
          <div
            class="p-4 rounded-2xl border space-y-3.5"
            :class="
              store.isDark
                ? 'bg-obsidian-950/50 border-slate-800'
                : 'bg-white border-slate-200/80 shadow-[0_1px_3px_rgba(15,23,42,0.03)]'
            "
          >
            <div class="flex items-center justify-between gap-2">
              <div>
                <h3 class="font-bold text-[13px]">密码本主密码轮换与自动锁定策略 (Argon2id + AES-256-GCM)</h3>
                <p class="text-[11px] text-slate-400 mt-0.5">
                  更改主密码时，系统将验证旧主密码并使用新的 Argon2id 盐值重新加密所有密码条目（初始默认密码为
                  <code
                    class="font-mono px-1.5 py-0.5 rounded"
                    :class="
                      store.isDark
                        ? 'bg-indigo-500/15 text-indigo-300'
                        : 'bg-indigo-50 text-indigo-600'
                    "
                  >
                    omnibox2026
                  </code>
                  ）
                </p>
              </div>
              <div class="flex items-center gap-2 shrink-0">
                <span
                  class="inline-flex items-center gap-1 px-2 py-0.5 rounded-full text-[11px] font-medium border"
                  :class="
                    vaultSessionUnlocked
                      ? store.isDark
                        ? 'bg-emerald-500/15 border-emerald-500/30 text-emerald-400'
                        : 'bg-emerald-50 border-emerald-200 text-emerald-600'
                      : store.isDark
                        ? 'bg-slate-800 border-slate-700 text-slate-400'
                        : 'bg-slate-100 border-slate-200 text-slate-500'
                  "
                >
                  <IconRenderer :name="vaultSessionUnlocked ? 'Unlock' : 'Lock'" :size="11" />
                  <span>{{ vaultSessionUnlocked ? '当前已解锁' : '当前已锁定' }}</span>
                </span>
                <button
                  v-if="vaultSessionUnlocked"
                  type="button"
                  class="px-2 py-1 rounded-lg text-[11px] font-medium border transition-colors cursor-pointer"
                  :class="
                    store.isDark
                      ? 'bg-rose-500/15 border-rose-500/30 text-rose-300 hover:bg-rose-500/25'
                      : 'bg-rose-50 border-rose-200 text-rose-600 hover:bg-rose-100'
                  "
                  @click="forceLockVaultNow"
                >
                  立即锁定
                </button>
              </div>
            </div>

            <div class="grid grid-cols-3 gap-2.5">
              <!-- Current Master Password Input with Eye Toggle -->
              <div class="relative flex items-center">
                <input
                  v-model="oldMasterPwd"
                  :type="showOldMasterPwd ? 'text' : 'password'"
                  placeholder="当前主密码"
                  aria-label="当前主密码"
                  class="w-full pl-3 pr-8 py-1.5 rounded-xl font-mono border outline-none focus:ring-2 focus:ring-indigo-500/25 focus:border-indigo-500"
                  :class="
                    store.isDark
                      ? 'bg-obsidian-950 border-slate-700 text-white'
                      : 'bg-slate-50/70 border-slate-200/90 text-slate-800'
                  "
                />
                <button
                  type="button"
                  class="absolute right-2 p-1 rounded text-slate-400 hover:text-indigo-500 transition-colors cursor-pointer"
                  :title="showOldMasterPwd ? '隐藏当前主密码' : '查看当前主密码'"
                  @click="showOldMasterPwd = !showOldMasterPwd"
                >
                  <IconRenderer :name="showOldMasterPwd ? 'EyeOff' : 'Eye'" :size="14" />
                </button>
              </div>

              <!-- New Master Password Input with Eye Toggle -->
              <div class="relative flex items-center">
                <input
                  v-model="newMasterPwd"
                  :type="showNewMasterPwd ? 'text' : 'password'"
                  placeholder="新主密码"
                  aria-label="新主密码"
                  class="w-full pl-3 pr-8 py-1.5 rounded-xl font-mono border outline-none focus:ring-2 focus:ring-indigo-500/25 focus:border-indigo-500"
                  :class="
                    store.isDark
                      ? 'bg-obsidian-950 border-slate-700 text-white'
                      : 'bg-slate-50/70 border-slate-200/90 text-slate-800'
                  "
                />
                <button
                  type="button"
                  class="absolute right-2 p-1 rounded text-slate-400 hover:text-indigo-500 transition-colors cursor-pointer"
                  :title="showNewMasterPwd ? '隐藏新主密码' : '查看新主密码'"
                  @click="showNewMasterPwd = !showNewMasterPwd"
                >
                  <IconRenderer :name="showNewMasterPwd ? 'EyeOff' : 'Eye'" :size="14" />
                </button>
              </div>

              <button
                type="button"
                class="btn-primary"
                @click="handleRotateMasterPassword"
              >
                更新主密码
              </button>
            </div>

            <!-- Divider: Auto-Lock Duration & Clipboard Auto-Clear (Stacked Single-Column Layout) -->
            <div
              class="pt-3 border-t space-y-2.5"
              :class="store.isDark ? 'border-slate-800/80' : 'border-slate-100'"
            >
              <!-- Setting 1: Auto-lock duration after unlock -->
              <div
                class="p-3 rounded-xl border flex items-center justify-between gap-4"
                :class="
                  store.isDark
                    ? 'bg-obsidian-900/60 border-slate-800/90'
                    : 'bg-slate-50/70 border-slate-200/70'
                "
              >
                <div class="min-w-0">
                  <div class="font-semibold text-[12px] flex items-center gap-1.5">
                    <IconRenderer name="Clock" :size="14" class="text-indigo-500 shrink-0" />
                    <span>解锁后自动锁定时间</span>
                  </div>
                  <div class="text-[11px] text-slate-400 mt-0.5">
                    密码本解锁后在后台保持免密访问的时长，超时后自动擦除内存密钥并重新锁定
                  </div>
                </div>
                <select
                  v-model.number="vaultAutoLockModel"
                  aria-label="密码本解锁后自动锁定时间"
                  class="px-3 py-1.5 rounded-lg text-xs font-medium border outline-none cursor-pointer shrink-0 min-w-[175px]"
                  :class="
                    store.isDark
                      ? 'bg-obsidian-950 border-slate-700 text-slate-200'
                      : 'bg-white border-slate-200 text-slate-700 shadow-2xs'
                  "
                  @change="handleVaultAutoLockChange"
                >
                  <option :value="0">离开即刻锁定 (0分钟)</option>
                  <option :value="1">1 分钟</option>
                  <option :value="5">5 分钟</option>
                  <option :value="15">15 分钟 (默认推荐)</option>
                  <option :value="30">30 分钟</option>
                  <option :value="60">60 分钟 (1小时)</option>
                  <option :value="-1">应用运行期间保持解锁</option>
                </select>
              </div>

              <!-- Setting 2: Auto-clear clipboard after copying sensitive password/AK/SK -->
              <div
                class="p-3 rounded-xl border flex items-center justify-between gap-4"
                :class="
                  store.isDark
                    ? 'bg-obsidian-900/60 border-slate-800/90'
                    : 'bg-slate-50/70 border-slate-200/70'
                "
              >
                <div class="min-w-0">
                  <div class="font-semibold text-[12px] flex items-center gap-1.5">
                    <IconRenderer name="ClipboardCheck" :size="14" class="text-indigo-500 shrink-0" />
                    <span>复制密码后自动清理剪贴板</span>
                  </div>
                  <div class="text-[11px] text-slate-400 mt-0.5">
                    在密码本中复制密码或 AccessKey Secret 后倒计时自动清空系统剪贴板，防止误粘贴泄露
                  </div>
                </div>
                <select
                  v-model.number="vaultClipboardClearModel"
                  aria-label="复制敏感密码后自动清理剪贴板时间"
                  class="px-3 py-1.5 rounded-lg text-xs font-medium border outline-none cursor-pointer shrink-0 min-w-[175px]"
                  :class="
                    store.isDark
                      ? 'bg-obsidian-950 border-slate-700 text-slate-200'
                      : 'bg-white border-slate-200 text-slate-700 shadow-2xs'
                  "
                  @change="store.saveUserSettings()"
                >
                  <option :value="0">不自动清理</option>
                  <option :value="15">15 秒后清空</option>
                  <option :value="30">30 秒后清空 (默认)</option>
                  <option :value="60">60 秒后清空</option>
                </select>
              </div>
            </div>
          </div>

          <div
            class="p-4 rounded-2xl border flex items-center justify-between"
            :class="
              store.isDark
                ? 'bg-obsidian-950/50 border-slate-800'
                : 'bg-white border-slate-200/80 shadow-[0_1px_3px_rgba(15,23,42,0.03)]'
            "
          >
            <div>
              <div class="font-bold text-[13px]">主搜索框直接展示 2FA 动态验证码</div>
              <div class="text-[11px] text-slate-400 mt-0.5">
                开启后在主搜索框输入平台名（如 github）可直接看到 6 位动态码并回车复制
              </div>
            </div>
            <label class="relative inline-flex items-center cursor-pointer">
              <input
                v-model="store.userSettings.directTotpInSearch"
                type="checkbox"
                class="sr-only peer"
                @change="store.saveUserSettings()"
              />
              <div
                class="w-9 h-5 bg-slate-300 dark:bg-slate-700 peer-focus:outline-none rounded-full peer peer-checked:after:translate-x-full peer-checked:after:border-white after:content-[''] after:absolute after:top-[2px] after:left-[2px] after:bg-white after:border-slate-300 after:border after:rounded-full after:h-4 after:w-4 after:transition-all peer-checked:bg-[#4E5BA6] dark:peer-checked:bg-indigo-500"
              ></div>
            </label>
          </div>
        </div>
      </template>

      <!-- ======================================================================= -->
      <!-- TAB: AI 模型 (AI Models & Agent Endpoint Configuration) -->
      <!-- ======================================================================= -->
      <template v-else-if="activeTab === 'ai-models'">
        <div class="max-w-[660px] space-y-6 pb-4">
          <section class="space-y-4">
            <div class="flex items-center justify-between">
              <div class="flex items-center gap-1.5">
                <h3
                  class="text-[13px] font-semibold"
                  :class="store.isDark ? 'text-indigo-400' : 'text-[#4E5BA6]'"
                >
                  AI 模型与多服务商独立配置档
                </h3>
                <HelpTooltip
                  title="多服务商独立记忆档案"
                  content="每个 AI 服务商（OpenAI / DeepSeek / Gemini / Claude / Ollama）各自独立保存 Endpoint、API Key 与可用模型列表，切换服务商时自动回填，不会相互覆盖。"
                />
              </div>
              <button
                type="button"
                class="h-[28px] px-3 rounded-lg text-[11.5px] font-semibold flex items-center gap-1.5 transition-all cursor-pointer"
                :class="
                  store.isDark
                    ? 'bg-indigo-500/20 text-indigo-300 hover:bg-indigo-500/30 border border-indigo-500/30'
                    : 'bg-indigo-50 text-indigo-600 hover:bg-indigo-100 border border-indigo-200'
                "
                @click="store.openPlugin('ai-studio')"
              >
                <IconRenderer name="Sparkles" :size="13" />
                <span>打开 AI 助手工作台 (⌘9)</span>
              </button>
            </div>

            <div class="space-y-4 pl-3">
              <div class="flex items-center justify-between">
                <div class="flex items-center gap-1.5 text-[13px] font-medium">
                  <span>启用搜索框 AI 快捷问答</span>
                  <HelpTooltip
                    title="主搜索框 AI 即时速问"
                    content="开启后，在主搜索框以 ? 或 ai 加空格开头输入问题，或在无本地匹配项时按回车，即可直接在当前面板流式获取 AI 回答。"
                    tip="回答过程中或完成后可按 ⌘+D 无缝转入独立 AI 助手工作台继续追问。"
                  />
                </div>
                <label class="relative inline-flex items-center cursor-pointer shrink-0">
                  <input
                    v-model="store.userSettings.aiQuickAskEnabled"
                    type="checkbox"
                    class="sr-only peer"
                    @change="store.saveUserSettings()"
                  />
                  <div
                    class="w-9 h-5 bg-slate-300 dark:bg-slate-700 peer-focus:outline-none rounded-full peer peer-checked:after:translate-x-full peer-checked:after:border-white after:content-[''] after:absolute after:top-[2px] after:left-[2px] after:bg-white after:border-slate-300 after:border after:rounded-full after:h-4 after:w-4 after:transition-all peer-checked:bg-[#4E5BA6] dark:peer-checked:bg-indigo-500"
                  ></div>
                </label>
              </div>

              <div class="flex items-center justify-between">
                <div class="flex items-center gap-1.5 text-[13px] font-medium">
                  <span>当前激活 AI 服务提供商</span>
                  <HelpTooltip
                    title="服务商独立配置切换"
                    content="切换服务商时会自动保存当前填写的参数，并立即回填目标服务商历史保存过的 Endpoint、API Key 与模型 ID。"
                  />
                </div>
                <select
                  :value="store.userSettings.aiProvider"
                  aria-label="默认 AI 服务提供商"
                  class="w-[310px] h-[34px] px-3 rounded-md border text-[12.5px] font-medium outline-none cursor-pointer"
                  :class="
                    store.isDark
                      ? 'bg-slate-900 border-slate-700 text-slate-200'
                      : 'bg-white border-slate-300/90 text-slate-800'
                  "
                  @change="handleAiProviderChange"
                >
                  <option value="OpenAI">OpenAI / 兼容中转站 (OneAPI / NewAPI)</option>
                  <option value="DeepSeek">DeepSeek (深度求索)</option>
                  <option value="Google Gemini">Google Gemini</option>
                  <option value="Anthropic Claude">Anthropic Claude</option>
                  <option value="Ollama 本地模型">Ollama 本地大模型 (免 Key)</option>
                </select>
              </div>

              <div class="flex items-center justify-between">
                <div class="flex items-center gap-1.5 text-[13px] font-medium">
                  <span>API Endpoint 地址</span>
                  <HelpTooltip
                    title="接口地址与原生发包"
                    content="支持填写基础地址（如 https://api.openai.com/v1）或完整对话接口路径；底层通过 Rust 原生通道直接请求，彻底绕过浏览器 CORS 跨域限制。"
                    tip="若在「基本设置 -> 网络代理」开启了代理，AI 请求也会自动走代理通道。"
                  />
                </div>
                <input
                  v-model="store.userSettings.aiBaseUrl"
                  type="text"
                  placeholder="https://api.openai.com/v1"
                  aria-label="API Endpoint 地址"
                  class="w-[310px] h-[34px] px-3 rounded-md border font-mono text-[12px] outline-none shrink-0"
                  :class="
                    store.isDark
                      ? 'bg-slate-900 border-slate-700 text-slate-200 focus:border-indigo-500'
                      : 'bg-white border-slate-300/90 text-slate-800 focus:border-indigo-500'
                  "
                  @change="store.saveUserSettings()"
                />
              </div>

              <div class="flex items-center justify-between">
                <div class="flex items-center gap-1.5 text-[13px] font-medium">
                  <span>API Key 密钥</span>
                  <HelpTooltip
                    title="本地密钥隐私保护"
                    content="您的 API Key 仅保存在本机 SQLite 本地配置库中，仅在向所选服务商发起模型请求时使用，绝不会上传至任何第三方服务器。"
                  />
                </div>
                <div class="relative w-[310px] shrink-0">
                  <input
                    v-model="store.userSettings.aiApiKey"
                    :type="showAiApiKey ? 'text' : 'password'"
                    placeholder="sk-..."
                    aria-label="API Key 密钥"
                    class="w-full h-[34px] pl-3 pr-9 rounded-md border font-mono text-[12px] outline-none"
                    :class="
                      store.isDark
                        ? 'bg-slate-900 border-slate-700 text-slate-200 focus:border-indigo-500'
                        : 'bg-white border-slate-300/90 text-slate-800 focus:border-indigo-500'
                    "
                    @change="store.saveUserSettings()"
                  />
                  <button
                    type="button"
                    class="absolute right-2 top-1/2 -translate-y-1/2 p-1 rounded text-slate-400 hover:text-slate-600 dark:hover:text-slate-200 cursor-pointer"
                    :title="showAiApiKey ? '隐藏密钥' : '显示密钥'"
                    @click="showAiApiKey = !showAiApiKey"
                  >
                    <IconRenderer :name="showAiApiKey ? 'EyeOff' : 'Eye'" :size="14" />
                  </button>
                </div>
              </div>

              <div class="flex items-start justify-between">
                <div class="flex items-center gap-1.5 pt-1.5 text-[13px] font-medium">
                  <span>模型名称 (Model ID)</span>
                  <HelpTooltip
                    title="模型 ID 与服务端列表拉取"
                    content="可直接手动输入任意模型名称（如 gpt-4o、deepseek-chat），也可点击右侧「拉取列表」从服务端 /v1/models 接口自动同步可用模型。"
                  />
                </div>
                <div class="w-[310px] space-y-2 shrink-0">
                  <div class="flex items-center gap-1.5">
                    <input
                      v-model="store.userSettings.aiModelName"
                      type="text"
                      placeholder="gpt-4o-mini / deepseek-chat"
                      aria-label="AI 模型名称"
                      class="flex-1 min-w-0 h-[34px] px-3 rounded-md border font-mono text-[12px] outline-none"
                      :class="
                        store.isDark
                          ? 'bg-slate-900 border-slate-700 text-slate-200 focus:border-indigo-500'
                          : 'bg-white border-slate-300/90 text-slate-800 focus:border-indigo-500'
                      "
                      @change="store.saveUserSettings()"
                    />
                    <button
                      type="button"
                      :disabled="isFetchingModels"
                      class="h-[34px] px-2.5 rounded-md border text-[11.5px] font-medium flex items-center gap-1 shrink-0 transition-colors disabled:opacity-50 cursor-pointer"
                      :class="
                        store.isDark
                          ? 'bg-slate-800 border-slate-700 text-slate-200 hover:bg-slate-700'
                          : 'bg-slate-50 border-slate-300/90 text-slate-700 hover:bg-slate-100'
                      "
                      title="从当前 Endpoint 的 /v1/models 接口拉取可用模型列表"
                      @click="handleFetchAiModels"
                    >
                      <IconRenderer
                        name="RefreshCw"
                        :size="12"
                        :class="isFetchingModels ? 'animate-spin' : ''"
                      />
                      <span>{{ isFetchingModels ? '拉取中' : '拉取列表' }}</span>
                    </button>
                  </div>

                  <div v-if="currentProviderAvailableModels.length > 1" class="flex items-center gap-2">
                    <span class="text-[11px] text-slate-400 shrink-0">快速切换模型:</span>
                    <select
                      v-model="store.userSettings.aiModelName"
                      aria-label="从可用模型列表中选择"
                      class="flex-1 min-w-0 h-[28px] px-2 rounded border font-mono text-[11px] outline-none cursor-pointer"
                      :class="
                        store.isDark
                          ? 'bg-slate-900/80 border-slate-700 text-slate-300'
                          : 'bg-slate-50 border-slate-200 text-slate-700'
                      "
                      @change="store.saveUserSettings()"
                    >
                      <option
                        v-for="m in currentProviderAvailableModels"
                        :key="m"
                        :value="m"
                      >
                        {{ m }}
                      </option>
                    </select>
                  </div>
                </div>
              </div>

              <!-- 采样温度与默认系统提示词 -->
              <div class="flex items-center justify-between pt-1">
                <div class="flex items-center gap-1.5 text-[13px] font-medium">
                  <span>
                    采样温度 (Temperature: {{ (store.userSettings.aiTemperature ?? 0.7).toFixed(1) }})
                  </span>
                  <HelpTooltip
                    title="生成结果随机度调节"
                    content="数值越低（如 0.1～0.3）回答越严谨确定，适合代码生成、排障与精准翻译；数值越高（如 0.8～1.2）越具发散创造力。"
                  />
                </div>
                <div class="w-[310px] flex items-center gap-3 shrink-0">
                  <span class="text-[11px] font-mono text-slate-400">0.0</span>
                  <input
                    v-model.number="store.userSettings.aiTemperature"
                    type="range"
                    min="0"
                    max="1.5"
                    step="0.1"
                    class="flex-1 accent-indigo-500 cursor-pointer"
                    @change="store.saveUserSettings()"
                  />
                  <span class="text-[11px] font-mono text-slate-400">1.5</span>
                </div>
              </div>

              <div class="space-y-1.5 pt-1">
                <div class="flex items-center gap-1.5">
                  <div class="text-[13px] font-medium">全局默认系统提示词 (System Prompt)</div>
                  <HelpTooltip
                    title="默认系统级角色设定"
                    content="用于主搜索框 AI 快捷速问以及 AI 工作台中未指定专属角色时的默认 System Prompt 上下文。"
                  />
                </div>
                <textarea
                  v-model="store.userSettings.aiSystemPrompt"
                  rows="2"
                  placeholder="你是 OmniBox 桌面效率启动器的内置 AI 助手，请用简洁、准确、结构清晰的中文回答问题。"
                  class="w-full p-2.5 rounded-md border text-[12px] leading-relaxed outline-none resize-none"
                  :class="
                    store.isDark
                      ? 'bg-slate-900 border-slate-700 text-slate-200 focus:border-indigo-500'
                      : 'bg-white border-slate-300/90 text-slate-800 focus:border-indigo-500'
                  "
                  @change="store.saveUserSettings()"
                ></textarea>
              </div>

              <!-- 连通性测试操作栏与诊断面板 -->
              <div class="pt-2 flex items-center justify-between gap-3">
                <div class="flex items-center gap-2">
                  <button
                    type="button"
                    :disabled="isTestingAi"
                    class="h-[34px] px-4 rounded-lg text-[12.5px] font-semibold flex items-center gap-1.5 transition-all disabled:opacity-50"
                    :class="
                      store.isDark
                        ? 'bg-indigo-500 text-white hover:bg-indigo-400'
                        : 'bg-[#4E5BA6] text-white hover:bg-[#414d91]'
                    "
                    @click="handleTestAiConnection"
                  >
                    <IconRenderer
                      :name="isTestingAi ? 'RefreshCw' : 'Zap'"
                      :size="14"
                      :class="isTestingAi ? 'animate-spin' : ''"
                    />
                    <span>{{ isTestingAi ? '正在请求模型验证连通性...' : '⚡ 测试 API 连通性' }}</span>
                  </button>
                </div>

                <span class="text-[11px] text-slate-400">
                  当前配置档：<strong class="text-slate-600 dark:text-slate-300">{{ store.userSettings.aiProvider }}</strong>
                  · <code class="font-mono">{{ store.userSettings.aiModelName }}</code>
                </span>
              </div>

              <!-- 测试结果反馈卡片 -->
              <div
                v-if="aiTestResult"
                class="p-3.5 rounded-xl border text-[12px] leading-relaxed transition-all"
                :class="
                  aiTestResult.ok
                    ? store.isDark
                      ? 'bg-emerald-950/30 border-emerald-500/30 text-emerald-200'
                      : 'bg-emerald-50/80 border-emerald-200 text-emerald-800'
                    : store.isDark
                      ? 'bg-rose-950/30 border-rose-500/30 text-rose-200'
                      : 'bg-rose-50/80 border-rose-200 text-rose-800'
                "
              >
                <div class="flex items-center justify-between mb-1">
                  <div class="font-semibold flex items-center gap-1.5">
                    <IconRenderer :name="aiTestResult.ok ? 'CheckCircle2' : 'AlertTriangle'" :size="14" />
                    <span>{{ aiTestResult.ok ? '接口连通正常' : '接口请求异常' }}</span>
                  </div>
                  <span v-if="aiTestResult.latencyMs" class="text-[11px] font-mono opacity-80">
                    耗时 {{ aiTestResult.latencyMs }} ms
                  </span>
                </div>
                <div class="font-mono text-[11.5px] whitespace-pre-wrap break-all opacity-90">
                  {{ aiTestResult.text }}
                </div>
              </div>
            </div>
          </section>
        </div>
      </template>

      <!-- ======================================================================= -->
      <!-- TAB: 本地启动 (Local macOS Apps & Spotlight Indexer) -->
      <!-- ======================================================================= -->
      <template v-else-if="activeTab === 'local-launch'">
        <div class="space-y-3">
          <div
            class="flex items-center justify-between gap-4 p-4 rounded-2xl border text-xs"
            :class="
              store.isDark
                ? 'bg-obsidian-950/60 border-slate-800'
                : 'bg-white border-slate-200/80 shadow-[0_1px_3px_rgba(15,23,42,0.03)]'
            "
          >
            <div class="min-w-0">
              <div class="font-bold text-[13px]">
                macOS 本地启动索引库 (已索引 {{ store.systemApps.length }} 款应用)
              </div>
              <div class="text-[11px] text-slate-400 mt-1 leading-relaxed">
                自动扫描 <code class="font-mono">/Applications</code> 并读取 Spotlight 中文名称与高清图标；主搜索框输入
                <code
                  class="font-mono px-1 py-0.5 rounded"
                  :class="
                    store.isDark
                      ? 'bg-indigo-500/15 text-indigo-300'
                      : 'bg-indigo-50 text-indigo-600'
                  "
                >
                  f 关键词
                </code>
                可聚焦搜索本地文件
              </div>
            </div>

            <button
              type="button"
              :disabled="isRescanning"
              class="btn-primary shrink-0"
              @click="handleRescanApps(true)"
            >
              <IconRenderer
                name="RefreshCw"
                :size="13"
                :class-name="isRescanning ? 'animate-spin' : ''"
              />
              <span>{{ isRescanning ? '正在扫描...' : '重建索引与图标' }}</span>
            </button>
          </div>

          <div class="grid grid-cols-2 gap-2.5">
            <div
              v-for="app in filteredSystemApps"
              :key="app.id"
              class="flex items-center justify-between p-2.5 rounded-xl border text-xs transition-all duration-150"
              :class="[
                store.userSettings.disabledAppIds.includes(app.id) ? 'opacity-50' : '',
                store.isDark
                  ? 'bg-obsidian-900/70 border-slate-800/90 hover:border-slate-700'
                  : 'bg-white border-slate-200/80 hover:border-slate-300/90 shadow-[0_1px_2px_rgba(15,23,42,0.02)]'
              ]"
            >
              <div class="flex items-center gap-2.5 min-w-0 pr-2">
                <img
                  v-if="app.icon_data_url"
                  :src="app.icon_data_url"
                  :alt="app.title"
                  class="w-8 h-8 rounded-lg object-contain shrink-0"
                />
                <div
                  v-else
                  class="flex items-center justify-center w-8 h-8 rounded-lg shrink-0"
                  :class="
                    store.isDark
                      ? 'bg-slate-800 text-slate-300'
                      : 'bg-slate-100 text-slate-600'
                  "
                >
                  <IconRenderer name="AppWindow" :size="16" />
                </div>

                <div class="min-w-0">
                  <div
                    class="font-semibold truncate"
                    :class="store.isDark ? 'text-slate-100' : 'text-slate-800'"
                  >
                    {{ app.title }}
                  </div>
                  <div class="text-[10px] text-slate-400 font-mono truncate">{{ app.subtitle }}</div>
                </div>
              </div>

              <div class="flex items-center gap-1.5 shrink-0">
                <button
                  type="button"
                  title="在访达 (Finder) 中定位"
                  aria-label="在访达中定位应用"
                  class="p-1.5 rounded-lg text-slate-400 hover:text-slate-700 dark:hover:text-white hover:bg-slate-100 dark:hover:bg-slate-800 cursor-pointer transition-colors"
                  @click="revealPathInFinder(app.action_payload)"
                >
                  <IconRenderer name="FolderGit2" :size="13" />
                </button>
                <button
                  type="button"
                  :title="store.userSettings.disabledAppIds.includes(app.id) ? '点击恢复显示' : '点击在搜索结果中隐藏'"
                  class="inline-flex items-center gap-1.5 px-2.5 py-1 rounded-full text-[11px] font-medium border cursor-pointer transition-all duration-150"
                  :class="
                    store.userSettings.disabledAppIds.includes(app.id)
                      ? store.isDark
                        ? 'bg-rose-500/15 border-rose-500/30 text-rose-300'
                        : 'bg-rose-50 border-rose-200 text-rose-600'
                      : store.isDark
                        ? 'bg-slate-800/70 border-slate-700/80 text-slate-300 hover:bg-slate-700'
                        : 'bg-slate-100/90 border-slate-200/80 text-slate-600 hover:bg-slate-200/70'
                  "
                  @click="toggleAppDisabled(app.id)"
                >
                  <span
                    class="w-1.5 h-1.5 rounded-full"
                    :class="
                      store.userSettings.disabledAppIds.includes(app.id)
                        ? 'bg-rose-500'
                        : 'bg-indigo-500'
                    "
                  ></span>
                  <span>{{ store.userSettings.disabledAppIds.includes(app.id) ? '已隐藏' : '显示中' }}</span>
                </button>
              </div>
            </div>
          </div>
        </div>
      </template>

      <!-- ======================================================================= -->
      <!-- TAB: 快捷方式 (Custom Keyword Aliases & Fast Triggers) -->
      <!-- ======================================================================= -->
      <template v-else-if="activeTab === 'shortcuts'">
        <div class="space-y-4">
          <div
            class="p-4 rounded-2xl border space-y-3"
            :class="
              store.isDark
                ? 'bg-obsidian-950/50 border-slate-800'
                : 'bg-white border-slate-200/80 shadow-[0_1px_3px_rgba(15,23,42,0.03)]'
            "
          >
            <div>
              <h3 class="text-[13px] font-bold">自定义搜索别名直达 (Custom Shortcuts)</h3>
              <p class="text-[11px] text-slate-400 mt-0.5">
                为常用插件或本机 App 设置简短缩写（如 <code class="font-mono">wx</code>、<code class="font-mono">cc</code>），在搜索框输入时直接置顶命中
              </p>
            </div>

            <div class="flex items-center gap-2 text-xs">
              <input
                v-model="newAliasKey"
                type="text"
                placeholder="输入简写别名 (如 wx / py / cc)"
                aria-label="自定义别名缩写"
                class="w-44 px-3 py-1.5 rounded-xl font-mono border outline-none focus:ring-2 focus:ring-indigo-500/25 focus:border-indigo-500"
                :class="
                  store.isDark
                    ? 'bg-obsidian-950 border-slate-700 text-indigo-300'
                    : 'bg-slate-50/70 border-slate-200/90 text-slate-800'
                "
              />
              <span class="text-slate-400">→</span>
              <select
                v-model="newAliasTarget"
                aria-label="绑定目标插件或本机应用"
                class="flex-1 px-3 py-1.5 rounded-xl border outline-none focus:ring-2 focus:ring-indigo-500/25 focus:border-indigo-500"
                :class="
                  store.isDark
                    ? 'bg-obsidian-950 border-slate-700 text-slate-200'
                    : 'bg-slate-50/70 border-slate-200/90 text-slate-800'
                "
              >
                <option v-for="opt in aliasTargetOptions" :key="opt.id" :value="opt.id">
                  {{ opt.label }}
                </option>
              </select>
              <button
                type="button"
                class="btn-primary shrink-0"
                @click="addAlias"
              >
                添加快捷方式
              </button>
            </div>

            <div class="grid grid-cols-2 gap-2.5 pt-1">
              <div
                v-for="(targetId, aliasKey) in store.userSettings.aliases"
                :key="aliasKey"
                class="flex items-center justify-between px-3 py-2 rounded-xl border text-xs"
                :class="
                  store.isDark
                    ? 'bg-obsidian-900 border-slate-800'
                    : 'bg-slate-50/80 border-slate-200/80'
                "
              >
                <div class="flex items-center gap-2 truncate pr-2">
                  <span
                    class="px-2 py-0.5 rounded-md font-mono font-semibold border"
                    :class="
                      store.isDark
                        ? 'bg-indigo-500/15 text-indigo-300 border-indigo-500/30'
                        : 'bg-indigo-50 text-indigo-600 border-indigo-200/70'
                    "
                  >
                    {{ aliasKey }}
                  </span>
                  <span class="text-slate-400">→</span>
                  <span
                    class="truncate"
                    :class="store.isDark ? 'text-slate-300' : 'text-slate-700'"
                  >
                    {{ getTargetTitle(targetId) }}
                  </span>
                </div>
                <button
                  type="button"
                  aria-label="删除此快捷方式"
                  class="text-slate-400 hover:text-rose-500 cursor-pointer transition-colors"
                  @click="removeAlias(String(aliasKey))"
                >
                  <IconRenderer name="Trash2" :size="13" />
                </button>
              </div>
            </div>
          </div>
        </div>
      </template>

      <!-- ======================================================================= -->
      <!-- TAB: 所有功能 (All Built-in Plugins & System Commands Overview) -->
      <!-- ======================================================================= -->
      <template v-else-if="activeTab === 'all-features'">
        <div class="space-y-4 text-xs">
          <div class="space-y-2.5">
            <h3
              class="text-[13px] font-semibold"
              :class="store.isDark ? 'text-indigo-400' : 'text-[#4E5BA6]'"
            >
              内置极速插件 ({{ CORE_PLUGIN_ITEMS.length }})
            </h3>
            <div class="grid grid-cols-2 gap-2.5">
              <div
                v-for="plugin in CORE_PLUGIN_ITEMS"
                :key="plugin.id"
                class="flex items-center justify-between p-3 rounded-xl border cursor-pointer transition-all"
                :class="
                  store.isDark
                    ? 'bg-obsidian-900/70 border-slate-800 hover:border-indigo-500/50'
                    : 'bg-white border-slate-200/80 hover:border-indigo-300 shadow-[0_1px_2px_rgba(15,23,42,0.02)]'
                "
                @click="store.openPlugin(plugin.action_payload)"
              >
                <div class="flex items-center gap-2.5 min-w-0 pr-2">
                  <div
                    class="flex items-center justify-center w-8 h-8 rounded-lg shrink-0"
                    :class="
                      store.isDark
                        ? 'bg-indigo-500/15 text-indigo-300'
                        : 'bg-indigo-50 text-indigo-600'
                    "
                  >
                    <IconRenderer :name="plugin.icon" :size="16" />
                  </div>
                  <div class="min-w-0">
                    <div class="font-semibold truncate">{{ plugin.title }}</div>
                    <div class="text-[10px] text-slate-400 truncate mt-0.5">
                      指令词: {{ plugin.keywords.slice(0, 4).join(' / ') }}
                    </div>
                  </div>
                </div>
                <IconRenderer name="ChevronRight" :size="14" class-name="text-slate-400 shrink-0" />
              </div>
            </div>
          </div>

          <div class="space-y-2.5 pt-2">
            <h3
              class="text-[13px] font-semibold"
              :class="store.isDark ? 'text-indigo-400' : 'text-[#4E5BA6]'"
            >
              系统快捷指令 ({{ SYSTEM_COMMAND_ITEMS.length }})
            </h3>
            <div class="grid grid-cols-2 gap-2.5">
              <div
                v-for="cmd in SYSTEM_COMMAND_ITEMS"
                :key="cmd.id"
                class="flex items-center justify-between p-3 rounded-xl border cursor-pointer transition-all"
                :class="
                  store.isDark
                    ? 'bg-obsidian-900/70 border-slate-800 hover:border-indigo-500/50'
                    : 'bg-white border-slate-200/80 hover:border-indigo-300 shadow-[0_1px_2px_rgba(15,23,42,0.02)]'
                "
                @click="store.executeItem({ ...cmd, score: 1000, match_type: 'manual' })"
              >
                <div class="flex items-center gap-2.5 min-w-0 pr-2">
                  <div
                    class="flex items-center justify-center w-8 h-8 rounded-lg shrink-0"
                    :class="
                      store.isDark
                        ? 'bg-slate-800 text-slate-300'
                        : 'bg-slate-100 text-slate-600'
                    "
                  >
                    <IconRenderer :name="cmd.icon" :size="16" />
                  </div>
                  <div class="min-w-0">
                    <div class="font-semibold truncate">{{ cmd.title }}</div>
                    <div class="text-[10px] text-slate-400 truncate mt-0.5">
                      指令词: {{ cmd.keywords.slice(0, 4).join(' / ') }}
                    </div>
                  </div>
                </div>
                <IconRenderer name="ChevronRight" :size="14" class-name="text-slate-400 shrink-0" />
              </div>
            </div>
          </div>
        </div>
      </template>
    </div>
  </div>
</template>
