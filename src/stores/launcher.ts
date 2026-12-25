import { defineStore } from 'pinia'
import { ref, computed, watch } from 'vue'
import {
  SearchResultItem,
  SystemAppItem,
  TotpEntry,
  ExternalUtoolsPlugin,
  PortListenEntry,
  UserSettings,
  DEFAULT_USER_SETTINGS,
  DEFAULT_AI_PROVIDER_PROFILES,
  requestAiChatCompletion,
  fetchAiProviderModels,
  fetchListeningPorts,
  killPortProcess,
  queryLauncherItems,
  fetchSystemApps,
  triggerRescanSystemApps,
  searchSpotlightLocalFiles,
  revealPathInFinder,
  runSystemCommand,
  generateTotpCode,
  quickTranslateEnglish,
  kvGet,
  kvPut,
  recordUsage,
  getFrecencyMap,
  installUtoolsGlobalShim,
  isTauriEnv
} from '@/bridge/backend'
import { invoke } from '@tauri-apps/api/core'
import { listen } from '@tauri-apps/api/event'

const DEFAULT_TOTP_LIST: TotpEntry[] = [
  {
    id: 'totp-github',
    issuer: 'GitHub',
    account: 'dev@omnibox.io',
    secret: 'JBSWY3DPEHPK3PXP',
    period: 30,
    digits: 6,
    category: '开发平台'
  },
  {
    id: 'totp-aws',
    issuer: 'AWS Root Cloud',
    account: 'admin@aws-prod.internal',
    secret: 'KRUGS4ZANFZSAYJA',
    period: 30,
    digits: 6,
    category: '云服务'
  },
  {
    id: 'totp-google',
    issuer: 'Google Workspace',
    account: 'liyj@workspace.org',
    secret: 'MFRGGZDFMZTWQ2LK',
    period: 30,
    digits: 6,
    category: '办公套件'
  },
  {
    id: 'totp-cloudflare',
    issuer: 'Cloudflare ZeroTrust',
    account: 'secops@omnibox.io',
    secret: 'GEZDGNBVGY3TQOJQ',
    period: 30,
    digits: 6,
    category: '基础设施'
  }
]

const DEFAULT_EXTERNAL_PLUGINS: ExternalUtoolsPlugin[] = [
  {
    id: 'ext:regex-playground',
    pluginName: '正则可视化测试 (uTools 兼容插件)',
    description: '实时匹配高亮正则表达式，内置常用邮箱、IP、身份证、URL 正则模板库',
    version: '1.2.0',
    author: 'uTools Community',
    main: 'index.html',
    cmds: ['regex', '正则', 'zz', 'regexp'],
    installedAt: Date.now() - 86400000
  },
  {
    id: 'ext:timestamp-converter',
    pluginName: 'Unix 时间戳转换器 (uTools 兼容插件)',
    description: '毫秒/秒级 Unix 时间戳与 ISO8601 / 北京时间双向极速转换',
    version: '1.0.4',
    author: 'Rubick Ecosystem',
    main: 'index.html',
    cmds: ['time', 'timestamp', '时间戳', 'sjc'],
    installedAt: Date.now() - 3600000
  }
]

export const useLauncherStore = defineStore('launcher', () => {
  const urlParams =
    typeof window !== 'undefined' ? new URLSearchParams(window.location.search) : null
  const standaloneParam = urlParams?.get('standalone') || null
  const standaloneExtParam = urlParams?.get('ext') || null

  const searchQuery = ref('')
  const subInputQuery = ref('')
  const subInputPlaceholder = ref('在插件内检索或过滤...')
  const activePluginId = ref<string | null>(standaloneParam)
  const isStandaloneWindow = ref(Boolean(standaloneParam))
  const isWindowMaximized = ref(false)
  const isDetachedWindow = ref(Boolean(standaloneParam))
  const isPinnedOnTop = ref(false)
  const selectedIndex = ref(0)
  const isDark = ref(true)
  const results = ref<SearchResultItem[]>([])
  const searchLatencyMs = ref<number>(0.15)

  const pluginInitialPayload = ref<string>('')
  const isSuperPanelOpen = ref(false)
  const superPanelClipboard = ref<string>('')
  const superPanelTranslation = ref<string | null>(null)
  const aiAnswerState = ref<{
    question: string
    answer: string
    reasoningContent?: string | null
    model?: string
    latencyMs?: number
    totalTokens?: number | null
    error?: boolean
    loading: boolean
  } | null>(null)

  const toastMessage = ref<string | null>(null)
  const toastType = ref<'success' | 'info' | 'warning'>('success')
  let toastTimer: ReturnType<typeof setTimeout> | null = null
  let fileSearchTimer: ReturnType<typeof setTimeout> | null = null
  let currentSearchSeq = 0

  // Persistent Data & System Apps
  const systemApps = ref<SystemAppItem[]>([])
  const totpEntries = ref<TotpEntry[]>([])
  const totpLiveMap = ref<Record<string, { code: string; remaining: number }>>({})
  const cachedLocalIp = ref<string>('')
  const cachedListeningPorts = ref<PortListenEntry[]>([])
  let lastPortsScanAt = 0
  const externalPlugins = ref<ExternalUtoolsPlugin[]>([])
  const activeExternalPlugin = ref<ExternalUtoolsPlugin | null>(null)
  const userSettings = ref<UserSettings>({ ...DEFAULT_USER_SETTINGS })
  const usageStatsMap = ref<Record<string, number>>({})

  async function refreshLocalIp() {
    try {
      const ip = await runSystemCommand('sys:copy-local-ip')
      if (ip && ip.trim()) {
        cachedLocalIp.value = ip.trim()
      }
    } catch {
      // ignore
    }
  }

  function showToast(msg: string, type: 'success' | 'info' | 'warning' = 'success') {
    toastMessage.value = msg
    toastType.value = type
    if (toastTimer) clearTimeout(toastTimer)
    toastTimer = setTimeout(() => {
      toastMessage.value = null
    }, 2400)
  }

  function applyDarkClass(dark: boolean) {
    isDark.value = dark
    const root = document.documentElement
    if (dark) {
      root.classList.add('dark')
      root.classList.remove('light')
    } else {
      root.classList.remove('dark')
      root.classList.add('light')
    }
    kvPut('system', 'theme-dark', dark)
  }

  function toggleTheme() {
    const nextDark = !isDark.value
    applyDarkClass(nextDark)
    userSettings.value.themeMode = nextDark ? 'dark' : 'light'
    kvPut('system', 'user-settings', userSettings.value)
  }

  function setThemeMode(mode: 'system' | 'dark' | 'light') {
    userSettings.value.themeMode = mode
    if (mode === 'dark') {
      applyDarkClass(true)
    } else if (mode === 'light') {
      applyDarkClass(false)
    } else {
      const sysDark =
        typeof window !== 'undefined' &&
        window.matchMedia &&
        window.matchMedia('(prefers-color-scheme: dark)').matches
      applyDarkClass(sysDark)
    }
    kvPut('system', 'user-settings', userSettings.value)
  }

  function syncPreferencesToNative() {
    if (!isTauriEnv()) return
    const s = userSettings.value
    invoke('sync_native_preferences', {
      hideOnBlur: s.hideOnBlur !== false,
      detached: isDetachedWindow.value,
      superPanelEnabled: s.enableSuperPanel !== false,
      superPanelHoldMs: s.superPanelHoldMs ?? 250,
      superPanelTrigger: s.superPanelMouseTrigger || '长按鼠标右键',
      windowOpacity: s.windowOpacity ?? 98,
      launchAtLogin: s.launchAtLogin !== false,
      autoClearWindow: s.autoClearWindow || '立即清空'
    }).catch(() => {})
  }

  function syncCurrentAiFieldsToProfile() {
    const s = userSettings.value
    const curProvider = s.aiProvider || 'OpenAI'
    const profiles =
      s.aiProviderProfiles ||
      (JSON.parse(JSON.stringify(DEFAULT_AI_PROVIDER_PROFILES)) as Record<
        string,
        typeof DEFAULT_AI_PROVIDER_PROFILES['OpenAI']
      >)
    const existing = profiles[curProvider] || {
      baseUrl: DEFAULT_AI_PROVIDER_PROFILES[curProvider]?.baseUrl || 'https://api.openai.com/v1',
      apiKey: '',
      modelName: DEFAULT_AI_PROVIDER_PROFILES[curProvider]?.modelName || 'gpt-4o',
      availableModels: DEFAULT_AI_PROVIDER_PROFILES[curProvider]?.availableModels || []
    }
    profiles[curProvider] = {
      ...existing,
      baseUrl: s.aiBaseUrl ?? existing.baseUrl,
      apiKey: s.aiApiKey ?? existing.apiKey,
      modelName: s.aiModelName ?? existing.modelName
    }
    s.aiProviderProfiles = profiles
  }

  async function switchAiProvider(nextProvider: string) {
    // 1. Save current active fields into old provider's profile first
    syncCurrentAiFieldsToProfile()
    // 2. Load next provider's saved profile (or default)
    const profiles = userSettings.value.aiProviderProfiles || { ...DEFAULT_AI_PROVIDER_PROFILES }
    const target = profiles[nextProvider] || DEFAULT_AI_PROVIDER_PROFILES[nextProvider] || {
      baseUrl: 'https://api.openai.com/v1',
      apiKey: '',
      modelName: 'gpt-4o',
      availableModels: []
    }
    userSettings.value.aiProvider = nextProvider
    userSettings.value.aiBaseUrl = target.baseUrl
    userSettings.value.aiApiKey = target.apiKey
    userSettings.value.aiModelName = target.modelName
    await saveUserSettings()
  }

  async function saveUserSettings(next?: Partial<UserSettings>) {
    if (next) {
      userSettings.value = { ...userSettings.value, ...next }
    }
    syncCurrentAiFieldsToProfile()
    if (isTauriEnv() && userSettings.value.globalHotkey) {
      invoke('update_global_hotkey', { hotkey: userSettings.value.globalHotkey }).catch(() => {})
    }
    syncPreferencesToNative()
    await kvPut('system', 'user-settings', userSettings.value)
    await runSearch()
  }

  async function openSuperPanel(clipText: string) {
    activePluginId.value = null
    isSuperPanelOpen.value = true
    const clean = (clipText || '').trim()
    superPanelClipboard.value = clean
    superPanelTranslation.value = null
    if (clean && userSettings.value.quickTranslate !== false) {
      superPanelTranslation.value = await quickTranslateEnglish(clean, true)
    }
  }

  let activeQuickAskSeq = 0
  let quickAskListenerInstalled = false

  function ensureQuickAskStreamListener() {
    if (quickAskListenerInstalled || !isTauriEnv()) return
    quickAskListenerInstalled = true
    listen<{
      streamId: string
      content: string
      reasoningContent?: string | null
      model?: string
    }>('ai-stream-chunk', (event) => {
      const payload = event.payload
      if (!payload || payload.streamId !== `quick-ask-${activeQuickAskSeq}`) return
      if (!aiAnswerState.value) return
      aiAnswerState.value = {
        ...aiAnswerState.value,
        answer: payload.content || aiAnswerState.value.answer,
        reasoningContent: payload.reasoningContent || aiAnswerState.value.reasoningContent || null,
        model: payload.model || aiAnswerState.value.model,
        loading: false
      }
    }).catch(() => {})
  }

  async function triggerAiQuickAsk(question: string, customSystemPrompt?: string) {
    const cleanQ = question.replace(/^(\?|？|ai\s+)/i, '').trim()
    if (!cleanQ) return
    ensureQuickAskStreamListener()
    const seq = ++activeQuickAskSeq
    const provider = userSettings.value.aiProvider || 'OpenAI'
    const apiKey = (userSettings.value.aiApiKey || '').trim()
    const baseUrl = (userSettings.value.aiBaseUrl || '').trim().replace(/\/+$/, '')
    const model = (userSettings.value.aiModelName || 'gpt-4o').trim()

    aiAnswerState.value = {
      question: cleanQ,
      answer: '正在连接 AI 模型思考中...',
      model,
      loading: true,
      error: false
    }

    if (!apiKey && provider !== 'Ollama 本地模型') {
      aiAnswerState.value = {
        question: cleanQ,
        answer: `[${provider} · ${model}]\n尚未配置 API Key。请前往「个人中心 -> AI 模型」填写您的 API Key（或切换为 Ollama 本地模型），即可享受直达 AI 问答！`,
        model,
        loading: false,
        error: true
      }
      return
    }

    const sysPrompt =
      customSystemPrompt ||
      userSettings.value.aiSystemPrompt ||
      '你是 OmniBox 桌面极客工作台的内置 AI 助手，回答应简洁、准确、结构清晰，涉及代码时直接给出高质量可运行示例。'

    const proxyUrl =
      userSettings.value.proxyEnabled && userSettings.value.proxyHost
        ? userSettings.value.proxyHost.trim()
        : undefined

    try {
      const res = await requestAiChatCompletion({
        provider,
        baseUrl,
        apiKey,
        model,
        messages: [
          { role: 'system', content: sysPrompt },
          { role: 'user', content: cleanQ }
        ],
        temperature: userSettings.value.aiTemperature ?? 0.7,
        proxyUrl,
        streamId: `quick-ask-${seq}`
      })
      if (seq !== activeQuickAskSeq || !aiAnswerState.value) return
      aiAnswerState.value = {
        question: cleanQ,
        answer: res.content,
        reasoningContent: res.reasoningContent || null,
        model: res.model || model,
        latencyMs: res.latencyMs,
        totalTokens: res.totalTokens || null,
        loading: false,
        error: false
      }
    } catch (e) {
      if (seq !== activeQuickAskSeq || !aiAnswerState.value) return
      aiAnswerState.value = {
        question: cleanQ,
        answer: `请求 AI 接口失败: ${String(e)}`,
        model,
        loading: false,
        error: true
      }
    }
  }

  function buildQuickAskHandoffPayload(): string | null {
    if (!aiAnswerState.value) return null
    const isPending = Boolean(aiAnswerState.value.loading)
    return JSON.stringify({
      type: 'handoff-qa',
      question: aiAnswerState.value.question,
      answer: isPending ? '' : aiAnswerState.value.answer,
      isPending,
      reasoningContent: aiAnswerState.value.reasoningContent || null,
      model: aiAnswerState.value.model || userSettings.value.aiModelName
    })
  }

  function continueQuickAskInAiStudio() {
    const handoffPayload = buildQuickAskHandoffPayload()
    if (!handoffPayload) return
    activeQuickAskSeq++
    pluginInitialPayload.value = handoffPayload
    aiAnswerState.value = null
    openPlugin('ai-studio')
  }

  function openAiStudioWithAction(
    actionMode: 'translate' | 'explain' | 'summarize' | 'shell' | 'chat',
    inputText: string
  ) {
    isSuperPanelOpen.value = false
    aiAnswerState.value = null
    pluginInitialPayload.value = JSON.stringify({
      type: 'quick-action',
      actionMode,
      inputText: (inputText || '').trim()
    })
    openPlugin('ai-studio')
  }

  async function refreshSystemApps(clearIconCache = false) {
    if (clearIconCache) {
      systemApps.value = await triggerRescanSystemApps(true)
    } else {
      systemApps.value = await fetchSystemApps()
    }
    await runSearch()
  }

  async function refreshTotpCodes() {
    const map: Record<string, { code: string; remaining: number }> = {}
    for (const item of totpEntries.value) {
      try {
        map[item.id] = await generateTotpCode(item.secret, item.period, item.digits)
      } catch {
        map[item.id] = { code: '------', remaining: 30 }
      }
    }
    totpLiveMap.value = map
  }

  async function tryEvalQuickMath(q: string): Promise<SearchResultItem | null> {
    const trimmed = q.trim()
    if (!trimmed || trimmed.length < 2) return null
    if (!/[0-9]/.test(trimmed) || !/[+\-*/^%()=xXbB]|(\bsin\b|\bcos\b|\btan\b|\bsqrt\b|\blog\b|\bln\b)/i.test(trimmed)) {
      return null
    }
    try {
      let formatted: string | null = null
      if (isTauriEnv()) {
        formatted = await invoke<string | null>('eval_quick_math', { expr: trimmed })
      } else {
        const { evaluate } = await import('mathjs')
        const res = evaluate(trimmed)
        if (res !== undefined && res !== null && typeof res !== 'function') {
          formatted = typeof res === 'object' ? res.toString() : String(res)
        }
      }
      if (formatted && formatted !== 'undefined' && formatted !== 'NaN' && formatted !== trimmed) {
        return {
          id: 'quick:math',
          title: `= ${formatted}`,
          subtitle: `算式实时求值：${trimmed} （按 Enter 复制结果，按 Tab 送入计算稿纸）`,
          category: 'calc',
          icon: 'Calculator',
          keywords: [],
          action_payload: formatted,
          score: 9999,
          match_type: '实时计算',
          badge: '算式直达'
        }
      }
    } catch {
      // ignore
    }
    return null
  }

  function tryDetectQuickJson(q: string): SearchResultItem | null {
    if (!userSettings.value.smartClipboard) return null
    const trimmed = q.trim()
    if (
      (trimmed.startsWith('{') && trimmed.endsWith('}')) ||
      (trimmed.startsWith('[') && trimmed.endsWith(']'))
    ) {
      try {
        JSON.parse(trimmed)
        return {
          id: 'quick:json',
          title: '在 JSON 助手中打开并美化此 JSON',
          subtitle: `已识别合法 JSON 结构 (${trimmed.length} 字符) — 按 Enter 立即格式化与分析`,
          category: 'clipboard',
          icon: 'Braces',
          keywords: [],
          action_payload: trimmed,
          score: 9998,
          match_type: '智能感知',
          badge: 'JSON 感知'
        }
      } catch {
        // invalid json
      }
    }
    return null
  }

  async function runSearch() {
    const t0 = performance.now()
    const q = searchQuery.value
    const trimmed = q.trim()
    const seq = ++currentSearchSeq
    if (fileSearchTimer) {
      clearTimeout(fileSearchTimer)
      fileSearchTimer = null
    }

    // Check if user is entering Spotlight Local File Search mode (`f` or `f <query>` or `find <query>`)
    if (/^(f|find)(\s+.*)?$/i.test(trimmed)) {
      const hasSpace = /^(f|find)\s+/i.test(q)
      if (hasSpace) {
        const fileQuery = trimmed.replace(/^(f|find)\s*/i, '').trim()
        if (!fileQuery) {
          results.value = [
            {
              id: 'file-mode:hint',
              title: 'Spotlight 本地文件聚焦搜索模式',
              subtitle: '请继续输入文件名关键词（如：f Cargo.toml / f package.json / f report）',
              category: 'file',
              icon: 'FolderGit2',
              keywords: [],
              action_payload: '',
              score: 1000,
              match_type: '文件检索模式',
              badge: 'Spotlight'
            }
          ]
          selectedIndex.value = 0
          searchLatencyMs.value = 0.1
          return
        }

        // Debounce 100ms so rapid typing never spawns redundant mdfind processes
        fileSearchTimer = setTimeout(async () => {
          const ft0 = performance.now()
          const fileItems = await searchSpotlightLocalFiles(fileQuery)
          if (seq !== currentSearchSeq) return
          results.value = fileItems
          selectedIndex.value = 0
          searchLatencyMs.value = Number(Math.max(0.2, performance.now() - ft0).toFixed(2))
        }, 100)
        return
      }
    }

    const dynamicItems: Omit<SearchResultItem, 'score' | 'match_type'>[] = []

    // 1. Add scanned local macOS applications (excluding blacklisted apps)
    const disabledSet = new Set(userSettings.value.disabledAppIds || [])
    for (const app of systemApps.value) {
      if (disabledSet.has(app.id)) continue
      dynamicItems.push({
        id: app.id,
        title: app.title,
        subtitle: app.subtitle,
        category: 'app',
        icon: app.icon || 'AppWindow',
        icon_data_url: app.icon_data_url || null,
        keywords: app.keywords,
        action_payload: app.action_payload,
        badge: '本机应用'
      })
    }

    // 2. Add 2FA direct items if enabled in settings
    if (userSettings.value.directTotpInSearch) {
      for (const totp of totpEntries.value) {
        const live = totpLiveMap.value[totp.id] || { code: '......', remaining: 30 }
        dynamicItems.push({
          id: `totp-direct:${totp.id}`,
          title: `${totp.issuer} (${totp.account})`,
          subtitle: `2FA 动态验证码 • 剩余 ${live.remaining}s 刷新 • 按 Enter 直接复制验证码`,
          category: 'totp',
          icon: 'ShieldCheck',
          keywords: ['2fa', 'totp', 'otp', totp.issuer.toLowerCase(), totp.account.toLowerCase(), '验证码'],
          action_payload: live.code,
          badge: '2FA 直达',
          totpCode: live.code,
          totpRemaining: live.remaining
        })
      }
    }

    // 3. Add external uTools plugins
    for (const ext of externalPlugins.value) {
      dynamicItems.push({
        id: ext.id,
        title: ext.pluginName,
        subtitle: `${ext.description} (v${ext.version} · 关键词: ${ext.cmds.join(' / ')})`,
        category: 'plugin',
        icon: 'Blocks',
        keywords: [...ext.cmds, ext.pluginName],
        action_payload: ext.id,
        badge: 'uTools 插件'
      })
    }

    const matched = await queryLauncherItems(
      q,
      dynamicItems,
      userSettings.value.aliases,
      userSettings.value.maxResultsCount,
      userSettings.value.showAppRecommendation !== false
    )

    // Enrich `cmd:copy-local-ip` and `plugin:ip-studio` with live local IPv4 address so typing `ip` shows the IP right in the row
    let hasIpItem = false
    for (const item of matched) {
      if (item.id === 'cmd:copy-local-ip' || item.id === 'plugin:ip-studio') {
        hasIpItem = true
        if (cachedLocalIp.value) {
          if (item.id === 'cmd:copy-local-ip') {
            item.title = `查询并复制本机局域网 IP · ${cachedLocalIp.value}`
            item.subtitle = `当前局域网 IPv4 地址：${cachedLocalIp.value} （按 Enter 立即复制到剪贴板）`
          } else if (item.id === 'plugin:ip-studio') {
            item.subtitle = `本机出口 IP: ${cachedLocalIp.value} · 查询公网出口 IP (GeoJS/时区/ASN)、多网卡路由与 CIDR 子网划分`
          }
        }
      }
    }
    if (hasIpItem) {
      const prevIp = cachedLocalIp.value
      refreshLocalIp().then(() => {
        if (cachedLocalIp.value && cachedLocalIp.value !== prevIp) {
          if (searchQuery.value.trim().toLowerCase().includes('ip')) {
            runSearch()
          }
        }
      })
    }

    const finalResults: SearchResultItem[] = []

    // Smart Port Query Detection -> `:3000`, `:8080`, `port 5173`, `kill 3000`, `端口 8080`
    const portMatch = trimmed.match(/^(?::(\d{1,5})|(?:port|kill|lsof|端口)\s+:?(\d{1,5}))$/i)
    if (portMatch) {
      const targetPortNum = Number(portMatch[1] || portMatch[2])
      if (targetPortNum >= 1 && targetPortNum <= 65535) {
        // Trigger background refresh of listening ports if cache is older than 2.5s
        if (Date.now() - lastPortsScanAt > 2500) {
          lastPortsScanAt = Date.now()
          fetchListeningPorts(false)
            .then((list) => {
              cachedListeningPorts.value = list
              if (searchQuery.value.trim() === trimmed) {
                runSearch()
              }
            })
            .catch(() => {})
        }

        const matchedPortEntries = cachedListeningPorts.value.filter(
          (p) => p.port === targetPortNum
        )

        if (matchedPortEntries.length > 0) {
          for (const pe of matchedPortEntries) {
            finalResults.push({
              id: 'quick:port-studio',
              title: `端口 :${pe.port} 正在监听 · ${pe.displayName} (PID ${pe.pid})`,
              subtitle: `${pe.protocol} ${pe.rawEndpoint} · 内存 ${pe.memoryMb} MB · 运行 ${pe.elapsedTime} （按 Enter 进入管理）`,
              category: 'plugin',
              icon: 'Server',
              keywords: ['port', String(pe.port)],
              action_payload: `port:${pe.port}`,
              score: 9999,
              match_type: '端口占用',
              badge: pe.isPublicExposed ? '0.0.0.0 暴露' : '127.0.0.1 本机'
            })

            if (!pe.isSystemProtected) {
              finalResults.push({
                id: 'quick:port-kill',
                title: `立即释放端口 :${pe.port} — 终止 ${pe.displayName} (PID ${pe.pid})`,
                subtitle: `向进程 PID ${pe.pid} 发送终止信号并释放 :${pe.port} 端口（按 Enter 立即执行）`,
                category: 'command',
                icon: 'OctagonX',
                keywords: ['kill', String(pe.port)],
                action_payload: `${pe.pid}:${pe.port}:${pe.displayName}`,
                score: 9998,
                match_type: '一键释放',
                badge: 'Kill 进程'
              })
            }
          }
        } else {
          finalResults.push({
            id: 'quick:port-studio',
            title: `查询端口 :${targetPortNum} 监听状态`,
            subtitle:
              cachedListeningPorts.value.length > 0
                ? `当前未检测到进程监听 :${targetPortNum} 端口（空闲） · 按 Enter 打开「端口与进程管理」查看全量端口`
                : `正在扫描本机 :${targetPortNum} 端口占用情况... · 按 Enter 打开「端口与进程管理」`,
            category: 'plugin',
            icon: 'Server',
            keywords: ['port', String(targetPortNum)],
            action_payload: `port:${targetPortNum}`,
            score: 9999,
            match_type: '端口直达',
            badge: '端口监控'
          })
        }
      }
    }

    // Smart IPv4 / CIDR detection -> Direct jump to IP & Network Studio
    if (/^\d{1,3}(\.\d{1,3}){3}\/\d{1,2}$/.test(trimmed)) {
      finalResults.push({
        id: 'quick:ip-studio',
        title: `CIDR 子网划分计算：${trimmed}`,
        subtitle: '打开「IP 与网络工作台」计算网络地址、广播地址、可用主机范围、32位二进制位图与 VLSM 拆分',
        category: 'plugin',
        icon: 'Globe',
        keywords: ['cidr', 'ip', 'subnet'],
        action_payload: trimmed,
        score: 9998,
        match_type: '网段识别',
        badge: 'CIDR 直达'
      })
    } else if (/^\d{1,3}(\.\d{1,3}){3}$/.test(trimmed)) {
      finalResults.push({
        id: 'quick:ip-studio',
        title: `查询 IP 归属地 / 划分子网：${trimmed}`,
        subtitle: '打开「IP 与网络工作台」查询该 IP 的全球地理位置、ASN 运营商、时区或进行 CIDR 掩码划分',
        category: 'plugin',
        icon: 'Globe',
        keywords: ['ip', 'geo'],
        action_payload: trimmed,
        score: 9998,
        match_type: 'IP 识别',
        badge: 'IP 直达'
      })
    }

    // Smart Unit / Timestamp / Color / RMB Uppercase detection -> Direct jump to Unit & Format Studio
    if (/^#([0-9a-fA-F]{3}|[0-9a-fA-F]{6})$/.test(trimmed)) {
      finalResults.push({
        id: 'quick:unit-converter',
        title: `颜色格式转换 (${trimmed.toUpperCase()})`,
        subtitle: '打开「换算与格式工作台」查看 RGB / RGBA / HSL / CMYK / CSS 变量色值',
        category: 'plugin',
        icon: 'ArrowLeftRight',
        keywords: ['color', 'hex', 'rgb'],
        action_payload: trimmed,
        score: 9998,
        match_type: '色值识别',
        badge: '颜色转换'
      })
    } else if (/^1[5-9]\d{8}(\d{3})?$/.test(trimmed)) {
      const msVal = trimmed.length === 10 ? Number(trimmed) * 1000 : Number(trimmed)
      const dtStr = new Date(msVal).toLocaleString('zh-CN', { hour12: false })
      finalResults.push({
        id: 'quick:unit-converter',
        title: `时间戳转换：${trimmed} → ${dtStr}`,
        subtitle: '打开「换算与格式工作台」查看 ISO8601、当天零点/末刻与全球多时区对照',
        category: 'plugin',
        icon: 'ArrowLeftRight',
        keywords: ['timestamp', 'time'],
        action_payload: trimmed,
        score: 9998,
        match_type: '时间戳识别',
        badge: '时间转换'
      })
    } else if (
      /^-?\d+(\.\d+)?\s*(b|kb|mb|gb|tb|gib|mbps|km|m|cm|mm|in|ft|米|厘米|英寸|英尺|尺|里|亩|坪|平方米|公顷|l|ml|升|毫升|gal|kg|g|公斤|克|斤|两|lb|磅|oz|盎司|c|f|摄氏度|华氏度|kj|kcal|千焦|大卡|bar|psi|kpa|大写)$/i.test(
        trimmed
      )
    ) {
      finalResults.push({
        id: 'quick:unit-converter',
        title: `全量单位换算 / 财务大写：${trimmed}`,
        subtitle: '打开「换算与格式工作台」同屏查看该维度下所有公制、市制、英制单位换算矩阵',
        category: 'plugin',
        icon: 'ArrowLeftRight',
        keywords: ['unit', 'convert'],
        action_payload: trimmed,
        score: 9998,
        match_type: '单位识别',
        badge: '换算直达'
      })
    }

    const quickJson = tryDetectQuickJson(q)
    if (quickJson) finalResults.push(quickJson)

    const quickMath = await tryEvalQuickMath(q)
    if (quickMath) finalResults.push(quickMath)

    // Built-in instant geek commands: `uuid` / `guid` & `now`
    const lowerTrimmed = trimmed.toLowerCase()
    if (lowerTrimmed === 'uuid' || lowerTrimmed === 'guid') {
      const uuidVal =
        typeof crypto !== 'undefined' && crypto.randomUUID
          ? crypto.randomUUID()
          : 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'.replace(/[xy]/g, (c) => {
              const r = (Math.random() * 16) | 0
              const v = c === 'x' ? r : (r & 0x3) | 0x8
              return v.toString(16)
            })
      finalResults.push({
        id: 'quick:uuid',
        title: `UUID v4: ${uuidVal}`,
        subtitle: '已生成标准随机 UUID v4 — 按 Enter 立即复制到剪贴板',
        category: 'command',
        icon: 'KeyRound',
        keywords: ['uuid', 'guid'],
        action_payload: uuidVal,
        score: 9995,
        match_type: '快捷指令',
        badge: '指令直达'
      })
    } else if (lowerTrimmed === 'now') {
      const nowSec = Math.floor(Date.now() / 1000)
      const nowStr = new Date().toLocaleString('zh-CN', { hour12: false })
      finalResults.push({
        id: 'quick:timestamp',
        title: `当前时间戳：${nowSec} (${nowStr})`,
        subtitle: '秒级 Unix 时间戳 — 按 Enter 立即复制到剪贴板',
        category: 'command',
        icon: 'Clock',
        keywords: ['now', 'timestamp'],
        action_payload: String(nowSec),
        score: 9995,
        match_type: '快捷指令',
        badge: '指令直达'
      })
    }

    // Quick English -> Chinese Translation (Pure offline dictionary in search bar so it NEVER blocks typing)
    if (userSettings.value.quickTranslate !== false && trimmed.length >= 2) {
      const translated = await quickTranslateEnglish(trimmed, false)
      if (seq !== currentSearchSeq) return
      if (translated) {
        finalResults.push({
          id: 'quick:translate',
          title: `译：${translated}`,
          subtitle: `英文快速翻译 (${trimmed}) — 按 Enter 立即复制中文释义`,
          category: 'clipboard',
          icon: 'Globe',
          keywords: [],
          action_payload: translated,
          score: 9997,
          match_type: '英文速译',
          badge: '快速翻译'
        })
      }
    }

    finalResults.push(...matched)

    // AI Quick Ask Item (when AI Quick Ask is enabled and user prefixes with ? / ai or no strict match)
    if (
      userSettings.value.aiQuickAskEnabled !== false &&
      trimmed.length >= 2 &&
      (/^[?？]|^ai\s+/i.test(trimmed) || finalResults.length <= 2)
    ) {
      const cleanPrompt = trimmed.replace(/^([?？]|ai\s+)/i, '').trim() || trimmed
      const provider = userSettings.value.aiProvider || 'Google Gemini'
      finalResults.push({
        id: 'quick:ai-ask',
        title: `向 ${provider} 提问：${cleanPrompt}`,
        subtitle: `使用 ${userSettings.value.aiModelName || 'AI 模型'} 即时解答此问题（按 Enter 发送）`,
        category: 'command',
        icon: 'Sparkles',
        keywords: [],
        action_payload: cleanPrompt,
        score: /^[?？]|^ai\s+/i.test(trimmed) ? 9996 : 100,
        match_type: 'AI 问答',
        badge: 'AI 助手'
      })
    }

    results.value = finalResults
    selectedIndex.value = 0
    searchLatencyMs.value = Number(Math.max(0.08, performance.now() - t0).toFixed(2))
  }

  async function executeItem(item: SearchResultItem, revealOnly = false) {
    if (item.id === 'file-mode:hint' || !item.action_payload) {
      return
    }
    await recordUsage(item.id)
    usageStatsMap.value = getFrecencyMap()

    // Cmd + Enter on app or file -> Reveal in macOS Finder and close launcher window immediately
    if (revealOnly && (item.category === 'app' || item.category === 'file')) {
      const targetPath = item.action_payload
      searchQuery.value = ''
      toastMessage.value = null
      isDetachedWindow.value = false
      isWindowMaximized.value = false
      await hideAppWindow()
      await revealPathInFinder(targetPath)
      return
    }

    if (
      item.id === 'quick:math' ||
      item.id === 'quick:translate' ||
      item.id === 'quick:uuid' ||
      item.id === 'quick:timestamp'
    ) {
      await navigator.clipboard.writeText(item.action_payload)
      showToast(`已复制到剪贴板：${item.action_payload}`)
      return
    }

    if (item.id === 'quick:ai-ask') {
      await triggerAiQuickAsk(item.action_payload)
      return
    }

    if (item.id === 'quick:json') {
      pluginInitialPayload.value = item.action_payload
      openPlugin('json-studio')
      searchQuery.value = ''
      return
    }

    if (item.id === 'quick:ip-studio') {
      pluginInitialPayload.value = item.action_payload
      openPlugin('ip-studio')
      searchQuery.value = ''
      return
    }

    if (item.id === 'quick:port-studio') {
      pluginInitialPayload.value = item.action_payload
      openPlugin('port-studio')
      searchQuery.value = ''
      return
    }

    if (item.id === 'quick:port-kill') {
      const [pidStr, portStr, procLabel] = item.action_payload.split(':')
      const pidNum = Number(pidStr)
      if (pidNum > 1) {
        try {
          await killPortProcess(pidNum, false, false)
          showToast(`已终止进程 ${procLabel || pidNum} (PID ${pidNum})，端口 :${portStr} 已释放`)
          lastPortsScanAt = 0
          cachedListeningPorts.value = await fetchListeningPorts(false)
          await runSearch()
        } catch (e) {
          const errMsg = String((e as Error)?.message || e || '')
          if (errMsg.includes('PERMISSION_DENIED_NEED_ADMIN')) {
            try {
              await killPortProcess(pidNum, true, true)
              showToast(`已通过管理员权限终止进程 (PID ${pidNum})，端口 :${portStr} 已释放`)
              lastPortsScanAt = 0
              cachedListeningPorts.value = await fetchListeningPorts(false)
              await runSearch()
            } catch (adminErr) {
              showToast(`终止失败：${String(adminErr)}`, 'warning')
            }
          } else {
            showToast(`终止失败：${errMsg}`, 'warning')
          }
        }
      }
      return
    }

    if (item.id === 'quick:unit-converter') {
      pluginInitialPayload.value = item.action_payload
      openPlugin('unit-converter')
      searchQuery.value = ''
      return
    }

    if (item.category === 'totp' && item.totpCode) {
      await navigator.clipboard.writeText(item.totpCode)
      showToast(`已复制 ${item.title} 验证码：${item.totpCode}`)
      return
    }

    if (item.category === 'command') {
      try {
        const msg = await runSystemCommand(item.action_payload)
        if (item.action_payload === 'sys:copy-local-ip') {
          cachedLocalIp.value = msg.trim()
          await navigator.clipboard.writeText(msg.trim())
          showToast(`已复制本机局域网 IP：${msg.trim()}`)
        } else {
          showToast(msg)
        }
      } catch (e) {
        showToast(`命令执行失败：${String(e)}`, 'warning')
      }
      return
    }

    if (item.category === 'app' || item.category === 'file') {
      const targetPath = item.action_payload
      searchQuery.value = ''
      toastMessage.value = null
      isDetachedWindow.value = false
      isWindowMaximized.value = false
      if (isTauriEnv()) {
        try {
          await hideAppWindow()
          await invoke('launch_system_app', { appPath: targetPath })
        } catch {
          // silently ignore
        }
      }
      return
    }

    if (item.id.startsWith('ext:')) {
      const found = externalPlugins.value.find((p) => p.id === item.id)
      if (found) {
        activeExternalPlugin.value = found
        openPlugin('utools-runner')
      }
      return
    }

    if (item.category === 'plugin') {
      openPlugin(item.action_payload)
    }
  }

  function openPlugin(pluginId: string) {
    activePluginId.value = pluginId
    subInputQuery.value = ''
    const metaMap: Record<string, string> = {
      'calc-pad': '输入稿纸标题或搜索算式变量...',
      'json-studio': '输入 JSONPath 表达式过滤 (如 $.users[0] 或 .items)...',
      'diff-viewer': '在对比视图中高亮检索关键词...',
      'authenticator': '按平台名称、账户邮箱或分类筛选 2FA 令牌...',
      'password-vault': '搜索密码本中的网站、账号、备注...',
      'ip-studio': '输入任意公网 IP 查询归属地，或输入 CIDR (如 192.168.1.0/24) 划分子网...',
      'port-studio': '输入端口号 (如 3000 / 8080)、进程名 (node / redis)、PID 或项目目录过滤...',
      'unit-converter': '输入数值+单位 (如 500g / 100亩 / 1024mb)、时间戳或 #HEX 色值直接换算...',
      'ai-studio': '搜索历史 AI 会话标题或筛选内置 Prompt 角色指令...',
      'utools-hub': '搜索已挂载的 uTools 扩展或输入 plugin.json 配置...',
      'utools-runner': 'uTools 兼容沙箱子输入框 (window.utools.setSubInput)...',
      'user-center': '在个人中心搜索本机应用或配置项...'
    }
    subInputPlaceholder.value = metaMap[pluginId] || '在插件内检索...'
  }

  function closePlugin(returnToSearch = true) {
    if (isStandaloneWindow.value) {
      closeCurrentWindow()
      return
    }
    activePluginId.value = null
    activeExternalPlugin.value = null
    isWindowMaximized.value = false
    isDetachedWindow.value = false
    subInputQuery.value = ''
    if (isTauriEnv()) {
      if (returnToSearch) {
        invoke('return_to_native_launcher').catch(() => {})
      }
    } else {
      runSearch()
    }
  }

  function closeCurrentWindow() {
    if (isTauriEnv()) {
      invoke('close_current_window').catch(() => {})
    } else {
      activePluginId.value = null
      isDetachedWindow.value = false
      isWindowMaximized.value = false
    }
  }

  async function detachCurrentPluginToWindow() {
    if (isStandaloneWindow.value) {
      showToast('当前已是独立窗口，点击其它应用不会自动关闭', 'info')
      return
    }

    let targetPluginId = activePluginId.value
    let targetExtId = activeExternalPlugin.value?.id || ''

    // If user is currently in main search bar AI Quick Ask (either loading or answered) and presses Cmd+D:
    // Seamlessly hand off the running/completed QA session into a standalone AI Studio window!
    if (!targetPluginId && aiAnswerState.value) {
      const handoffPayload = buildQuickAskHandoffPayload()
      if (handoffPayload) {
        activeQuickAskSeq++
        pluginInitialPayload.value = handoffPayload
        aiAnswerState.value = null
        targetPluginId = 'ai-studio'
      }
    }

    // If in main launcher search list and a plugin is selected, allow detaching that selected plugin directly
    if (!targetPluginId) {
      const current = results.value[selectedIndex.value]
      if (current && current.category === 'plugin') {
        if (current.id.startsWith('ext:')) {
          const found = externalPlugins.value.find((p) => p.id === current.id)
          if (found) {
            targetPluginId = 'utools-runner'
            targetExtId = found.id
          }
        } else {
          targetPluginId = current.action_payload
        }
      }
    }

    if (targetPluginId) {
      // Allow active plugin (e.g. AiStudio) to flush its live session state before spawning standalone window
      try {
        const flushHook = (
          window as unknown as { __omniboxFlushBeforeDetach?: () => Promise<void> | void }
        ).__omniboxFlushBeforeDetach
        if (flushHook) {
          await flushHook()
        }
      } catch {
        // ignore hook error
      }
      const titleMap: Record<string, string> = {
        'calc-pad': '计算稿纸',
        'json-studio': 'JSON 助手',
        'diff-viewer': '文本对比',
        'authenticator': '2FA 验证码',
        'password-vault': '密码本',
        'ip-studio': 'IP 与网络工作台',
        'port-studio': '端口与进程管理',
        'unit-converter': '换算与格式工作台',
        'ai-studio': 'AI 助手与指令工作台',
        'utools-hub': 'uTools 插件中心',
        'user-center': '个人中心与设置'
      }
      const title =
        activePluginMeta.value?.name || titleMap[targetPluginId] || 'OmniBox 独立窗口'

      try {
        if (subInputQuery.value) {
          localStorage.setItem(
            `omnibox:standalone-subinput:${targetPluginId}`,
            subInputQuery.value
          )
        }
        if (pluginInitialPayload.value) {
          localStorage.setItem(
            `omnibox:standalone-payload:${targetPluginId}`,
            pluginInitialPayload.value
          )
        }
      } catch {
        // ignore storage errors
      }

      if (isTauriEnv()) {
        try {
          await invoke('spawn_detached_plugin_window', {
            pluginId: targetPluginId,
            extId: targetExtId || null,
            title
          })
          // Reset main launcher state cleanly after spawning standalone window
          activePluginId.value = null
          activeExternalPlugin.value = null
          subInputQuery.value = ''
          isDetachedWindow.value = false
          isWindowMaximized.value = false
          return
        } catch {
          // Fallback to in-window detach if window creation fails
        }
      }

      isDetachedWindow.value = true
      isPinnedOnTop.value = false
      showToast(`已将「${title}」切换为独立窗口`, 'info')
      return
    }

    // Fallback when in main search bar with no plugin open
    isDetachedWindow.value = !isDetachedWindow.value
    showToast(
      isDetachedWindow.value
        ? '已设为独立窗口模式（点击其它应用不会自动关闭）'
        : '已恢复浮动搜索框模式',
      'info'
    )
  }

  function toggleWindowMaximize() {
    isWindowMaximized.value = !isWindowMaximized.value
  }

  function minimizeAppWindow() {
    if (isTauriEnv()) {
      invoke('minimize_window').catch(() => {})
    }
  }

  function hideAppWindow() {
    if (isTauriEnv()) {
      invoke('hide_window').catch(() => {})
    }
  }

  function startDraggingWindow() {
    if (isTauriEnv()) {
      invoke('start_window_drag').catch(() => {})
    }
  }

  function togglePinOnTop() {
    isPinnedOnTop.value = !isPinnedOnTop.value
    if (isTauriEnv()) {
      invoke('set_window_always_on_top', { pinned: isPinnedOnTop.value }).catch(() => {})
    }
    showToast(isPinnedOnTop.value ? '已开启窗口置顶' : '已取消窗口置顶', 'info')
  }

  async function saveTotpEntries(list: TotpEntry[]) {
    totpEntries.value = list
    await kvPut('authenticator', 'entries', list)
    await refreshTotpCodes()
    await runSearch()
  }

  async function saveExternalPlugins(list: ExternalUtoolsPlugin[]) {
    externalPlugins.value = list
    await kvPut('utools-hub', 'plugins', list)
    await runSearch()
  }

  const activePluginMeta = computed(() => {
    if (!activePluginId.value) return null
    if (activePluginId.value === 'utools-runner' && activeExternalPlugin.value) {
      return {
        id: 'utools-runner',
        name: activeExternalPlugin.value.pluginName,
        icon: 'Blocks',
        badge: 'uTools 沙箱'
      }
    }
    const map: Record<string, { id: string; name: string; icon: string; badge: string }> = {
      'calc-pad': { id: 'calc-pad', name: '计算稿纸', icon: 'Calculator', badge: 'Calc Pad' },
      'json-studio': { id: 'json-studio', name: 'JSON 助手', icon: 'Braces', badge: 'JSON Studio' },
      'diff-viewer': { id: 'diff-viewer', name: '文本对比', icon: 'GitCompare', badge: 'Diff Viewer' },
      'authenticator': { id: 'authenticator', name: '2FA 验证码', icon: 'ShieldCheck', badge: 'TOTP 2FA' },
      'password-vault': { id: 'password-vault', name: '密码本', icon: 'KeyRound', badge: 'AES-256 Vault' },
      'ip-studio': { id: 'ip-studio', name: 'IP 与网络工作台', icon: 'Globe', badge: 'IP & CIDR Studio' },
      'port-studio': { id: 'port-studio', name: '端口与进程管理', icon: 'Server', badge: 'Port Studio' },
      'unit-converter': { id: 'unit-converter', name: '换算与格式工作台', icon: 'ArrowLeftRight', badge: 'Unit & Format' },
      'ai-studio': { id: 'ai-studio', name: 'AI 助手工作台', icon: 'Sparkles', badge: 'AI Studio' },
      'utools-hub': { id: 'utools-hub', name: 'uTools 插件中心', icon: 'Blocks', badge: '无限制挂载' },
      'user-center': { id: 'user-center', name: '个人中心与设置', icon: 'SlidersHorizontal', badge: 'Control Hub' }
    }
    return map[activePluginId.value] || null
  })

  async function initStore() {
    installUtoolsGlobalShim((copied) => {
      showToast(`已复制到剪贴板：${copied.slice(0, 32)}`)
    })

    // Parallelize all independent SQLite & native IPC reads to minimize cold-start latency
    const [savedSettings, savedDark, savedTotp, savedExtPlugins, fetchedApps] = await Promise.all([
      kvGet<UserSettings>('system', 'user-settings', DEFAULT_USER_SETTINGS),
      kvGet<boolean>('system', 'theme-dark', false),
      kvGet<TotpEntry[]>('authenticator', 'entries', DEFAULT_TOTP_LIST),
      kvGet<ExternalUtoolsPlugin[]>('utools-hub', 'plugins', DEFAULT_EXTERNAL_PLUGINS),
      fetchSystemApps()
    ])

    const mergedProfiles = {
      ...JSON.parse(JSON.stringify(DEFAULT_AI_PROVIDER_PROFILES)),
      ...(savedSettings?.aiProviderProfiles || {})
    }
    const activeProv = savedSettings?.aiProvider || DEFAULT_USER_SETTINGS.aiProvider || 'OpenAI'
    if (savedSettings?.aiBaseUrl || savedSettings?.aiApiKey || savedSettings?.aiModelName) {
      mergedProfiles[activeProv] = {
        ...(mergedProfiles[activeProv] || {}),
        baseUrl: savedSettings.aiBaseUrl || mergedProfiles[activeProv]?.baseUrl || 'https://api.openai.com/v1',
        apiKey: savedSettings.aiApiKey ?? mergedProfiles[activeProv]?.apiKey ?? '',
        modelName: savedSettings.aiModelName || mergedProfiles[activeProv]?.modelName || 'gpt-4o',
        availableModels: mergedProfiles[activeProv]?.availableModels || []
      }
    }

    userSettings.value = {
      ...DEFAULT_USER_SETTINGS,
      ...savedSettings,
      aiProviderProfiles: mergedProfiles,
      vaultAutoLockMinutes: savedSettings?.vaultAutoLockMinutes ?? DEFAULT_USER_SETTINGS.vaultAutoLockMinutes ?? 15,
      vaultClipboardClearSeconds:
        savedSettings?.vaultClipboardClearSeconds ?? DEFAULT_USER_SETTINGS.vaultClipboardClearSeconds ?? 30
    }

    // Apply themeMode (system / dark / light) and listen for OS appearance changes
    if (userSettings.value.themeMode) {
      setThemeMode(userSettings.value.themeMode)
    } else {
      applyDarkClass(savedDark)
    }

    if (typeof window !== 'undefined' && window.matchMedia) {
      window.matchMedia('(prefers-color-scheme: dark)').addEventListener('change', (e) => {
        if (userSettings.value.themeMode === 'system') {
          applyDarkClass(e.matches)
        }
      })
    }

    if (isTauriEnv() && userSettings.value.globalHotkey) {
      invoke('update_global_hotkey', { hotkey: userSettings.value.globalHotkey }).catch(() => {})
    }
    syncPreferencesToNative()
    usageStatsMap.value = getFrecencyMap()

    totpEntries.value = savedTotp
    externalPlugins.value = savedExtPlugins
    systemApps.value = fetchedApps

    if (standaloneParam) {
      openPlugin(standaloneParam)
      if (standaloneExtParam) {
        const foundExt = externalPlugins.value.find((p) => p.id === standaloneExtParam)
        if (foundExt) {
          activeExternalPlugin.value = foundExt
        }
      }
      try {
        const savedSub = localStorage.getItem(`omnibox:standalone-subinput:${standaloneParam}`)
        if (savedSub) {
          subInputQuery.value = savedSub
          localStorage.removeItem(`omnibox:standalone-subinput:${standaloneParam}`)
        }
        const savedPayload = localStorage.getItem(`omnibox:standalone-payload:${standaloneParam}`)
        if (savedPayload) {
          pluginInitialPayload.value = savedPayload
          localStorage.removeItem(`omnibox:standalone-payload:${standaloneParam}`)
        }
      } catch {
        // ignore
      }
    }

    // Render search results immediately without waiting for local IP or TOTP computation
    await runSearch()
    refreshLocalIp()
    refreshTotpCodes()

    // Listen for background incremental app index refresh from Rust cold-start cache sync
    if (isTauriEnv()) {
      listen<SystemAppItem[]>('sys-apps-updated', (event) => {
        if (Array.isArray(event.payload) && event.payload.length > 0) {
          systemApps.value = event.payload
          if (!activePluginId.value) {
            runSearch()
          }
        }
      }).catch(() => {})
    }

    setInterval(async () => {
      await refreshTotpCodes()
      if (!activePluginId.value && searchQuery.value.trim()) {
        for (const r of results.value) {
          if (r.category === 'totp') {
            const rawId = r.id.replace('totp-direct:', '')
            const live = totpLiveMap.value[rawId]
            if (live) {
              r.totpCode = live.code
              r.totpRemaining = live.remaining
              r.action_payload = live.code
              r.subtitle = `2FA 动态验证码 • 剩余 ${live.remaining}s 刷新 • 按 Enter 直接复制验证码`
            }
          }
        }
      }
    }, 1000)
  }

  watch(isDetachedWindow, () => {
    syncPreferencesToNative()
  })

  watch(searchQuery, () => {
    aiAnswerState.value = null
    if (!activePluginId.value) {
      runSearch()
    }
  })

  return {
    searchQuery,
    subInputQuery,
    subInputPlaceholder,
    activePluginId,
    activePluginMeta,
    isStandaloneWindow,
    isWindowMaximized,
    isDetachedWindow,
    isPinnedOnTop,
    selectedIndex,
    isDark,
    results,
    searchLatencyMs,
    pluginInitialPayload,
    isSuperPanelOpen,
    superPanelClipboard,
    superPanelTranslation,
    aiAnswerState,
    toastMessage,
    toastType,
    systemApps,
    totpEntries,
    totpLiveMap,
    cachedLocalIp,
    externalPlugins,
    activeExternalPlugin,
    userSettings,
    usageStatsMap,
    showToast,
    toggleTheme,
    setThemeMode,
    saveUserSettings,
    switchAiProvider,
    syncPreferencesToNative,
    openSuperPanel,
    triggerAiQuickAsk,
    continueQuickAskInAiStudio,
    openAiStudioWithAction,
    refreshSystemApps,
    runSearch,
    executeItem,
    openPlugin,
    closePlugin,
    closeCurrentWindow,
    detachCurrentPluginToWindow,
    toggleWindowMaximize,
    minimizeAppWindow,
    hideAppWindow,
    startDraggingWindow,
    togglePinOnTop,
    saveTotpEntries,
    saveExternalPlugins,
    initStore
  }
})

if ((import.meta as any).hot) {
  ;(import.meta as any).hot.accept(() => {
    window.location.reload()
  })
}
