/* Theme, search, menu, code copy, home tabs and the page outline. */
(() => {
  const root = document.documentElement
  const system = matchMedia('(prefers-color-scheme: dark)')
  const key = 'voice2text-theme'
  let preference
  try {
    preference = localStorage.getItem(key)
  } catch {}
  if (!['light', 'dark'].includes(preference)) preference = null

  function applyTheme() {
    const theme = preference || (system.matches ? 'dark' : 'light')
    root.dataset.theme = theme
    const button = document.querySelector('.theme-switch')
    if (button) {
      const label = `Switch to ${theme === 'dark' ? 'light' : 'dark'} theme`
      button.setAttribute('aria-label', label)
      button.title = label
    }
  }

  applyTheme()
  system.addEventListener('change', applyTheme)

  document.addEventListener('DOMContentLoaded', () => {
    const $ = (selector, parent = document) => parent.querySelector(selector)
    const all = (selector, parent = document) => Array.from(parent.querySelectorAll(selector))
    const baseDir = document.body.dataset.base || '.'
    const base = new URL(baseDir.endsWith('/') ? baseDir : baseDir + '/', location.href)
    let pages = []
    try {
      pages = JSON.parse($('#v2t-pages').textContent)
    } catch {}
    const here = location.pathname.replace(/index\.html$/, '')

    applyTheme()
    $('.theme-switch').addEventListener('click', () => {
      preference = root.dataset.theme === 'dark' ? 'light' : 'dark'
      try {
        localStorage.setItem(key, preference)
      } catch {}
      applyTheme()
    })

    const dialog = document.createElement('dialog')
    dialog.className = 'finder'
    dialog.innerHTML = `<div class="finder-head">
      <svg viewBox="0 0 24 24" aria-hidden="true"><circle cx="10.5" cy="10.5" r="6.5"/><path d="m15.5 15.5 5 5"/></svg>
      <input type="search" aria-label="Search" placeholder="Search" autocomplete="off" spellcheck="false">
      <strong hidden>Menu</strong>
      <button class="icon-button" aria-label="Close"><svg viewBox="0 0 24 24" aria-hidden="true"><path d="m6 6 12 12M6 18 18 6"/></svg></button>
    </div><nav class="results" aria-label="Documentation"><p role="status" hidden>No results</p></nav>`
    document.body.append(dialog)

    const input = $('input', dialog)
    const results = $('.results', dialog)
    const empty = $('p', results)
    const links = pages.map(({ title, url }) => {
      const link = document.createElement('a')
      link.textContent = title
      link.href = url
      if (new URL(link.href).pathname === here) link.setAttribute('aria-current', 'page')
      results.append(link)
      return link
    })
    let hits = []

    // Full-text search over the search.json that Zensical writes at build time.
    let index
    function loadIndex() {
      index ??= fetch(new URL('search.json', base))
        .then(response => response.ok ? response.json() : { items: [] })
        .then(data => (data.items || []).map(item => {
          const text = new DOMParser().parseFromString(`<body>${item.text || ''}`, 'text/html').body.textContent.replace(/\s+/g, ' ').trim()
          const title = new DOMParser().parseFromString(`<body>${item.title || ''}`, 'text/html').body.textContent
          const page = Array.isArray(item.path) ? item.path.join(' › ') : ''
          return { location: item.location, title, page, text, low: (title + ' ' + text).toLowerCase(), lowTitle: title.toLowerCase() }
        }))
        .catch(() => [])
      return index
    }

    function snippet(text, word) {
      const at = text.toLowerCase().indexOf(word)
      if (at < 0) return text.slice(0, 120)
      const start = Math.max(0, at - 40)
      return (start ? '…' : '') + text.slice(start, start + 140) + (start + 140 < text.length ? '…' : '')
    }

    let query = 0
    async function filter() {
      // Every call invalidates searches still waiting on the index, including a cleared box.
      const mine = ++query
      const words = input.value.trim().toLowerCase().split(/\s+/).filter(Boolean)
      for (const hit of hits) hit.remove()
      hits = []
      for (const link of links) link.hidden = words.length > 0
      results.scrollTop = 0
      if (!words.length) {
        empty.hidden = true
        return
      }
      const items = await loadIndex()
      if (mine !== query) return
      const found = items
        .filter(item => words.every(word => item.low.includes(word)))
        .map(item => ({ item, score: words.filter(word => item.lowTitle.includes(word)).length * 10 - Number(item.location.includes('#')) }))
        .sort((a, b) => b.score - a.score)
        .slice(0, 40)
      for (const { item } of found) {
        const link = document.createElement('a')
        link.href = new URL(item.location, base).href
        const title = document.createElement('span')
        title.textContent = item.page && item.page !== item.title ? `${item.title} · ${item.page}` : item.title
        const text = document.createElement('small')
        text.textContent = snippet(item.text, words[0])
        link.append(title, text)
        results.append(link)
        hits.push(link)
      }
      empty.hidden = hits.length > 0
    }

    function openFinder(menu = false) {
      input.value = ''
      input.hidden = menu
      $('.finder-head > svg', dialog).hidden = menu
      $('strong', dialog).hidden = !menu
      dialog.setAttribute('aria-label', menu ? 'Menu' : 'Search')
      filter()
      if (!dialog.open) dialog.showModal()
      if (menu) links[0]?.focus()
      else {
        input.focus()
        loadIndex()
      }
    }

    $('.search-trigger').addEventListener('click', () => openFinder())
    $('.menu-trigger').addEventListener('click', () => openFinder(true))
    $('.icon-button', dialog).addEventListener('click', () => dialog.close())
    input.addEventListener('input', filter)
    results.addEventListener('click', event => {
      if (event.target.closest('a')) dialog.close()
    })
    dialog.addEventListener('click', event => {
      if (event.target !== dialog) return
      const box = dialog.getBoundingClientRect()
      if (event.clientX < box.left || event.clientX > box.right || event.clientY < box.top || event.clientY > box.bottom) dialog.close()
    })
    dialog.addEventListener('keydown', event => {
      const visible = [...links, ...hits].filter(link => !link.hidden)
      if (event.key === 'Enter' && event.target === input) {
        event.preventDefault()
        visible[0]?.click()
        return
      }
      if (!visible.length || !['ArrowDown', 'ArrowUp'].includes(event.key)) return
      event.preventDefault()
      const index = visible.indexOf(document.activeElement)
      if (event.key === 'ArrowDown') visible[(index + 1) % visible.length].focus()
      else if (index === 0 && !input.hidden) input.focus()
      else visible[index <= 0 ? visible.length - 1 : index - 1].focus()
    })
    document.addEventListener('keydown', event => {
      if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === 'k') {
        event.preventDefault()
        openFinder()
      }
    })

    const timers = new WeakMap()

    async function copyCode(button, pre) {
      const text = pre.textContent.trimEnd()
      let copied = false
      try {
        await navigator.clipboard.writeText(text)
        copied = true
      } catch {
        const field = document.createElement('textarea')
        field.value = text
        field.readOnly = true
        field.style.cssText = 'position:fixed;top:0;left:0;opacity:0;font-size:16px'
        document.body.append(field)
        field.select()
        try {
          copied = document.execCommand('copy')
        } catch {}
        field.remove()
        button.focus({ preventScroll: true })
      }
      if (!copied) {
        const range = document.createRange()
        range.selectNodeContents(pre)
        const selection = getSelection()
        selection.removeAllRanges()
        selection.addRange(range)
        return
      }
      clearTimeout(timers.get(button))
      button.textContent = 'Copied'
      button.setAttribute('aria-label', 'Copied')
      timers.set(button, setTimeout(() => {
        button.textContent = 'Copy'
        button.setAttribute('aria-label', 'Copy')
      }, 1700))
    }

    const tabList = $('[role="tablist"]')
    if (tabList) {
      const tabs = all('[role="tab"]', tabList)
      const copy = $('.previews .copy')
      copy.setAttribute('aria-live', 'polite')
      copy.addEventListener('click', () => copyCode(copy, $('pre', copy.closest('.shell'))))

      function activate(tab) {
        for (const item of tabs) {
          const selected = item === tab
          item.setAttribute('aria-selected', String(selected))
          item.tabIndex = selected ? 0 : -1
          document.getElementById(item.getAttribute('aria-controls')).hidden = !selected
        }
        const panel = document.getElementById(tab.getAttribute('aria-controls'))
        const bar = $('.shell-head', panel)
        clearTimeout(timers.get(copy))
        copy.textContent = 'Copy'
        copy.setAttribute('aria-label', 'Copy shell command')
        if (bar) bar.append(copy)
      }

      for (const tab of tabs) {
        tab.addEventListener('click', () => activate(tab))
        tab.addEventListener('keydown', event => {
          const index = tabs.indexOf(tab)
          const next = {
            ArrowRight: (index + 1) % tabs.length,
            ArrowLeft: (index + tabs.length - 1) % tabs.length,
            Home: 0,
            End: tabs.length - 1
          }[event.key]
          if (typeof next !== 'number') return
          event.preventDefault()
          activate(tabs[next])
          tabs[next].focus()
        })
      }
    }

    // Mermaid diagrams, from the same CDN build Zensical's theme loads; redrawn when the theme changes.
    const diagrams = all('pre.mermaid')
    if (diagrams.length) {
      for (const pre of diagrams) pre.dataset.source = pre.textContent
      let mermaid
      const draw = async () => {
        mermaid ??= await new Promise((resolve, reject) => {
          const script = document.createElement('script')
          script.src = 'https://unpkg.com/mermaid@11/dist/mermaid.min.js'
          script.onload = () => resolve(window.mermaid)
          script.onerror = reject
          document.head.append(script)
        })
        mermaid.initialize({ startOnLoad: false, theme: root.dataset.theme === 'dark' ? 'dark' : 'neutral', fontFamily: getComputedStyle(root).getPropertyValue('--sans') })
        for (const pre of diagrams) {
          pre.removeAttribute('data-processed')
          pre.textContent = pre.dataset.source
        }
        await mermaid.run({ nodes: diagrams })
      }
      draw().catch(error => console.warn('Diagram could not be drawn:', error))
      new MutationObserver(() => draw().catch(() => {})).observe(root, { attributes: true, attributeFilter: ['data-theme'] })
    }

    const article = $('.article')
    if (!article) return

    for (const anchor of all('a[id^="__codelineno"]', article)) {
      anchor.setAttribute('aria-hidden', 'true')
      anchor.tabIndex = -1
    }

    for (const pre of all('pre:not(.mermaid)', article)) {
      const box = document.createElement('div')
      box.className = 'codebox'
      pre.before(box)
      box.append(pre)
      pre.tabIndex = 0
      const button = document.createElement('button')
      button.className = 'copy'
      button.textContent = 'Copy'
      button.setAttribute('aria-live', 'polite')
      button.addEventListener('click', () => copyCode(button, pre))
      box.append(button)
    }

    // Code in table cells breaks only after a dot, underscore, slash or hyphen, never mid-word.
    for (const code of all('table code', article)) {
      if (code.children.length) continue
      const parts = code.textContent.split(/(?<=[._/-])/)
      if (parts.length < 2) continue
      code.replaceChildren(...parts.flatMap((part, i) => i ? [document.createElement('wbr'), part] : [part]))
    }

    for (const table of all('table', article)) {
      const box = document.createElement('div')
      box.className = 'table-box'
      table.before(box)
      box.append(table)
      box.tabIndex = 0
    }

    const outline = $('.outline')
    const toggle = $('.toc-toggle')
    const toc = all('#outline-links a[href^="#"]').map(link => ({
      link,
      heading: document.getElementById(decodeURIComponent(link.hash.slice(1)))
    })).filter(item => item.heading)

    function expand(open) {
      outline.classList.toggle('expanded', open)
      toggle.setAttribute('aria-expanded', String(open))
    }

    toggle.addEventListener('click', () => expand(!outline.classList.contains('expanded')))
    for (const { link } of toc) link.addEventListener('click', () => expand(false))

    let current
    let queued = false
    function markSection() {
      queued = false
      if (!toc.length) return
      const threshold = $('.site-header').offsetHeight + 46
      let active = toc[0]
      for (const item of toc) {
        if (item.heading.getBoundingClientRect().top <= threshold) active = item
        else break
      }
      if (window.scrollY + window.innerHeight >= root.scrollHeight - 3) active = toc[toc.length - 1]
      if (current === active) return
      current?.link.removeAttribute('aria-current')
      current = active
      current.link.setAttribute('aria-current', 'location')
      if (getComputedStyle(outline).position === 'sticky') {
        const linkRect = current.link.getBoundingClientRect()
        const box = outline.getBoundingClientRect()
        if (linkRect.bottom > box.bottom) outline.scrollTop += linkRect.bottom - box.bottom + 12
        if (linkRect.top < box.top) outline.scrollTop -= box.top - linkRect.top + 12
      }
    }

    function schedule() {
      if (queued) return
      queued = true
      requestAnimationFrame(markSection)
    }

    window.addEventListener('scroll', schedule, { passive: true })
    window.addEventListener('resize', schedule)
    window.addEventListener('load', schedule)
    window.addEventListener('hashchange', schedule)
    article.addEventListener('toggle', schedule, true)
    markSection()
  })
})()
