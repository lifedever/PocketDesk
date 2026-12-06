// PocketDesk 官网交互（中英文共用）：版本号和下载按钮、录屏进入视口才加载和播放、拷贝命令、记住语言
const base = new URL('..', document.currentScript.src)
const reduceMotion = matchMedia('(prefers-reduced-motion: reduce)')

// 语言：手动切换过就记下，中文页不再按系统语言自动跳转
for (const a of document.querySelectorAll('[data-lang-switch]')) {
  a.addEventListener('click', () => { try { localStorage.setItem('pd-lang', a.dataset.langSwitch) } catch {} })
}
try { if (!localStorage.getItem('pd-lang')) localStorage.setItem('pd-lang', document.documentElement.lang) } catch {}

// 语言下拉（template.mjs langSwitch）：按钮的 aria-expanded 跟着开关。不支持锚点定位时按按钮的位置摆；
// 不支持 popover 时（html.no-popover，head 里标的）自己开关：点按钮、点外面、Esc
const langButton = document.querySelector('.nav-lang[popovertarget]')
const langMenu = document.getElementById('lang-menu')
if (langButton && langMenu) {
  if (document.documentElement.classList.contains('no-popover')) {
    const set = (open) => {
      langMenu.classList.toggle('is-open', open)
      langButton.setAttribute('aria-expanded', String(open))
    }
    langButton.addEventListener('click', () => set(!langMenu.classList.contains('is-open')))
    document.addEventListener('click', (e) => { if (!e.target.closest('.lang-switch')) set(false) })
    document.addEventListener('keydown', (e) => {
      if (e.key === 'Escape' && langMenu.classList.contains('is-open')) { set(false); langButton.focus() }
    })
  } else {
    const anchored = window.CSS?.supports?.('position-area: block-end') ?? false
    const place = () => {
      const r = langButton.getBoundingClientRect()
      langMenu.style.top = `${r.bottom + 8}px`
      langMenu.style.right = `${Math.max(8, document.documentElement.clientWidth - r.right)}px`
    }
    langMenu.addEventListener('toggle', (e) => {
      const open = e.newState === 'open'
      langButton.setAttribute('aria-expanded', String(open))
      if (open && !anchored) place()
    })
    if (!anchored) addEventListener('resize', () => { if (langMenu.matches(':popover-open')) place() })
  }
}

// 版本号、下载：读 latest.json（和电脑端检查更新同一个文件）。还没发过版时按钮保持「即将开放下载」
fetch(new URL(`latest.json?t=${Date.now()}`, base), { cache: 'no-store' })
  .then((r) => (r.ok ? r.json() : null))
  .then((info) => {
    if (!info?.version) return
    for (const el of document.querySelectorAll('[data-version]')) el.textContent = `v${info.version}`
    const entry = info.checksums?.arm64 ?? (info.downloads?.arm64 ? { url: info.downloads.arm64 } : null)
    if (!entry?.url) return
    for (const a of document.querySelectorAll('[data-download]')) {
      a.href = new URL(entry.url, base).href
      a.removeAttribute('aria-disabled')
      a.querySelector('span').textContent = a.dataset.label
    }
  })
  .catch(() => {})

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
