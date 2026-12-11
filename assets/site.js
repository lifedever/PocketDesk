// PocketDesk 官网交互（中英文共用）：版本号和下载按钮、录屏进入视口才加载和播放、拷贝命令、记住语言
const base = new URL('..', document.currentScript.src)
const reduceMotion = matchMedia('(prefers-reduced-motion: reduce)')

// 语言：手动切换过就记下，中文页不再按系统语言自动跳转
for (const a of document.querySelectorAll('[data-lang-switch]')) {
  a.addEventListener('click', () => { try { localStorage.setItem('pd-lang', a.dataset.langSwitch) } catch {} })
}
try { if (!localStorage.getItem('pd-lang')) localStorage.setItem('pd-lang', document.documentElement.lang) } catch {}

// 下拉（语言、下载）：按钮 + popover，按钮的 aria-expanded 跟着开关。不支持锚点定位时按按钮的位置摆（右边对齐，下面放不下翻到上面，
// 滚动、改窗口大小时跟着挪）；不支持 popover 时（html.no-popover，head 里标的）自己开关：点按钮、点外面、Esc。点了里面的链接就收起
function dropdown(button, menu, root) {
  if (document.documentElement.classList.contains('no-popover')) {
    const set = (open) => {
      menu.classList.toggle('is-open', open)
      button.setAttribute('aria-expanded', String(open))
    }
    button.addEventListener('click', () => set(!menu.classList.contains('is-open')))
    document.addEventListener('click', (e) => { if (!root.contains(e.target)) set(false) })
    document.addEventListener('keydown', (e) => {
      if (e.key === 'Escape' && menu.classList.contains('is-open')) { set(false); button.focus() }
    })
    menu.addEventListener('click', (e) => { if (e.target.closest('a')) set(false) })
    return
  }
  const anchored = window.CSS?.supports?.('position-area: block-end') ?? false
  const place = () => {
    const r = button.getBoundingClientRect()
    const h = menu.offsetHeight
    const below = r.bottom + 8 + h <= innerHeight || r.top - 8 - h < 0
    menu.style.top = `${below ? r.bottom + 8 : r.top - 8 - h}px`
    menu.style.right = `${Math.max(8, document.documentElement.clientWidth - r.right)}px`
  }
  menu.addEventListener('toggle', (e) => {
    const open = e.newState === 'open'
    button.setAttribute('aria-expanded', String(open))
    if (open && !anchored) place()
  })
  if (!anchored) {
    const follow = () => { if (menu.matches(':popover-open')) place() }
    addEventListener('resize', follow)
    addEventListener('scroll', follow, { passive: true })
  }
  menu.addEventListener('click', (e) => { if (e.target.closest('a') && menu.matches(':popover-open')) menu.hidePopover() })
}

const langButton = document.querySelector('.nav-lang[popovertarget]')
const langMenu = document.getElementById('lang-menu')
if (langButton && langMenu) dropdown(langButton, langMenu, langButton.closest('.lang-switch'))

// 下载（template.mjs downloadButtons）：左边按钮下载这台电脑系统的版本，右边箭头展开全部版本（各带版本号）。
// 读 latest.json（Mac，和电脑端检查更新同一个文件）、latest-windows.json（x64、ARM64 两个包）；还没发过版的保持灰的
for (const more of document.querySelectorAll('.dl-more')) {
  const menu = document.getElementById(more.getAttribute('popovertarget'))
  if (menu) dropdown(more, menu, more.closest('.dl'))
}
const onWindows = /Windows/i.test(navigator.userAgent)
const builds = {} // mac / windows-x64 / windows-arm64 → { url, version }
let windowsArm = false

function showDownloads() {
  // 只在 Windows 上按架构选：在 Mac（Apple 芯片也是 arm）上看官网、给别的电脑下载 Windows 版时要的是 x64
  const mine = onWindows ? (windowsArm && builds['windows-arm64'] ? 'windows-arm64' : 'windows-x64') : 'mac'
  for (const a of document.querySelectorAll('.dl-main')) {
    const build = builds[mine]
    if (!build) continue
    enable(a, build.url)
    a.querySelector('span').textContent = mine === 'mac' ? a.dataset.labelMac : a.dataset.labelWindows
  }
  for (const a of document.querySelectorAll('.dl-menu [data-download]')) {
    const build = builds[a.dataset.download]
    if (!build) continue
    enable(a, build.url)
    a.querySelector('.dl-ver').textContent = `v${build.version}`
  }
}

function enable(a, url) {
  a.href = new URL(url, base).href
  a.removeAttribute('aria-disabled')
}

const latest = (name) => fetch(new URL(`${name}?t=${Date.now()}`, base), { cache: 'no-store' }).then((r) => (r.ok ? r.json() : null)).catch(() => null)

latest('latest.json').then((info) => {
  const url = info?.checksums?.arm64?.url ?? info?.downloads?.arm64
  if (!info?.version || !url) return
  builds.mac = { url, version: info.version }
  showDownloads()
})

latest('latest-windows.json').then(async (info) => {
  const x64 = info?.checksums?.x64?.url
  const arm = info?.checksums?.arm64?.url
  if (!info?.version || !x64) return
  // Chrome、Edge 能读出电脑架构，ARM 电脑的左边按钮直接给 ARM64 包；读不出（Firefox 等）给 x64，ARM64 在下拉里
  if (onWindows) {
    try {
      windowsArm = (await navigator.userAgentData?.getHighEntropyValues(['architecture']))?.architecture === 'arm'
    } catch {}
  }
  builds['windows-x64'] = { url: x64, version: info.version }
  if (arm) builds['windows-arm64'] = { url: arm, version: info.version }
  showDownloads()
})

// 微信内置浏览器不能下载安装包：下载按钮下面提示到浏览器里打开
if (/MicroMessenger/i.test(navigator.userAgent)) for (const tip of document.querySelectorAll('.wechat-tip')) tip.hidden = false

// 录屏：进入视口才加载（data-src）、播放，离开就暂停；「减弱动态效果」时不自动播放。
// 首屏笔记本和手机两段要一起开始，按所在的舞台分组同时播
const groups = new Map()
for (const v of document.querySelectorAll('video[data-src]')) {
  const box = v.closest('.stage, .panel') ?? v
  if (!groups.has(box)) groups.set(box, [])
  groups.get(box).push(v)
}
const stopped = new Set()   // 用户按了暂停的，回到视口也不自动播
const watcher = new IntersectionObserver((entries) => {
  for (const { target, isIntersecting } of entries) {
    for (const v of groups.get(target)) {
      if (!isIntersecting) { v.pause(); continue }
      if (reduceMotion.matches || stopped.has(target)) continue
      if (!v.src) { v.src = v.dataset.src; v.load() }
      v.currentTime = 0
      v.play().catch(() => {})
    }
  }
}, { threshold: 0.35 })
for (const box of groups.keys()) watcher.observe(box)
for (const button of document.querySelectorAll('.vtoggle')) {
  const box = button.closest('.stage, .panel')
  const sync = (paused) => {
    button.toggleAttribute('data-paused', paused)
    button.setAttribute('aria-label', paused ? button.dataset.play : button.dataset.pause)
  }
  if (reduceMotion.matches) sync(true)
  button.addEventListener('click', () => {
    const videos = groups.get(box) ?? []
    const pause = !button.hasAttribute('data-paused')
    if (pause) { stopped.add(box); for (const v of videos) v.pause() } else {
      stopped.delete(box)
      for (const v of videos) { if (!v.src) { v.src = v.dataset.src; v.load() } v.play().catch(() => {}) }
    }
    sync(pause)
  })
}

// 拷贝首次打开的命令（Invoker Commands；不支持的浏览器用点击兜底，只走一条）
// 微信等内置浏览器里 navigator.clipboard 可能用不了，退回选中文字再拷贝
function legacyCopy(text) {
  const area = document.createElement('textarea')
  area.value = text
  area.setAttribute('readonly', '')
  area.style.cssText = 'position:fixed;top:0;left:0;opacity:0'
  document.body.append(area)
  area.select()
  let ok = false
  try { ok = document.execCommand('copy') } catch {}
  area.remove()
  return ok
}
async function copy(button, target) {
  const label = (button.dataset.label ??= button.textContent)
  const text = target.innerText.trim()
  let ok = true
  try { await navigator.clipboard.writeText(text) } catch { ok = legacyCopy(text) }
  button.textContent = ok ? button.dataset.copiedText : button.dataset.failedText
  button.toggleAttribute('data-copied', ok)
  setTimeout(() => { button.textContent = label; button.removeAttribute('data-copied') }, 2000)
}
if ('CommandEvent' in window) {
  document.addEventListener('command', (event) => {
    if (event.command === '--copy') copy(event.source, event.target)
  }, true)
} else {
  document.addEventListener('click', (event) => {
    const button = event.target.closest('button[command="--copy"]')
    const target = button && document.getElementById(button.getAttribute('commandfor'))
    if (target) copy(button, target)
  })
}
