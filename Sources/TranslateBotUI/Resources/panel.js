(() => {
  'use strict';

  const STORAGE_KEY = 'translatorbot.theme';
  const BODY_PADDING_TOP = 16;
  const BODY_PADDING_BOTTOM = 40;
  const COPY_FEEDBACK_MS = 1500;

  const panelEl = document.getElementById('translatorPanel');
  const headerEl = document.getElementById('panelHeader');
  const themeBtn = document.getElementById('themeBtn');
  const pinBtn = document.getElementById('pinBtn');
  const closeBtn = document.getElementById('closeBtn');
  const sourceWrapEl = document.getElementById('sourceWrap');
  const sourceToggleBtn = document.getElementById('sourceToggle');
  const sourceTextEl = document.getElementById('sourceText');
  const bodyEl = document.getElementById('translationBody');
  const metaTextEl = document.getElementById('metaText');
  const copyBtn = document.getElementById('copyBtn');
  const copyLabelEl = document.getElementById('copyLabel');

  let currentSourceText = '';
  let currentTranslationText = '';
  let currentCopyText = '';
  let isPinned = false;
  let isSourceExpanded = false;
  let copyTimer = null;
  let isDragging = false;
  let lastReportedHeight = 0;

  function postToHost(payload) {
    try {
      const handler = window.webkit &&
        window.webkit.messageHandlers &&
        window.webkit.messageHandlers.translateBot;
      if (handler && typeof handler.postMessage === 'function') {
        handler.postMessage(payload);
      }
    } catch (_) {
      // Safe no-op outside WKWebView host
    }
  }

  function safeStorageGet(key) {
    try {
      return window.localStorage.getItem(key);
    } catch (_) {
      return null;
    }
  }

  function safeStorageSet(key, value) {
    try {
      window.localStorage.setItem(key, value);
    } catch (_) {
      // Ignore storage errors in sandboxed/file origins
    }
  }

  function safeStorageRemove(key) {
    try {
      window.localStorage.removeItem(key);
    } catch (_) {
      // Ignore storage errors
    }
  }

  function getEffectiveTheme() {
    const explicit = document.documentElement.getAttribute('data-theme');
    if (explicit === 'light' || explicit === 'dark') {
      return explicit;
    }
    const saved = safeStorageGet(STORAGE_KEY);
    if (saved === 'light' || saved === 'dark') {
      return saved;
    }
    return window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches
      ? 'dark'
      : 'light';
  }

  function applyTheme(preference, options = {}) {
    const { persist = true, notify = false } = options;
    if (preference === 'light' || preference === 'dark') {
      document.documentElement.setAttribute('data-theme', preference);
      if (persist) {
        safeStorageSet(STORAGE_KEY, preference);
      }
    } else {
      document.documentElement.removeAttribute('data-theme');
      if (persist) {
        safeStorageRemove(STORAGE_KEY);
      }
    }

    if (notify) {
      postToHost({
        type: 'themeChanged',
        theme: preference === 'light' || preference === 'dark' ? preference : 'system'
      });
    }
  }

  function initTheme() {
    const saved = safeStorageGet(STORAGE_KEY);
    if (saved === 'light' || saved === 'dark') {
      document.documentElement.setAttribute('data-theme', saved);
    }
  }

  function toggleTheme() {
    const next = getEffectiveTheme() === 'dark' ? 'light' : 'dark';
    applyTheme(next, { persist: true, notify: true });
    return next;
  }

  function isCJKChar(ch) {
    if (!ch) return false;
    const code = ch.charCodeAt(0);
    return (
      (code >= 0x4e00 && code <= 0x9fff) ||
      (code >= 0x3400 && code <= 0x4dbf) ||
      (code >= 0x3000 && code <= 0x303f) ||
      (code >= 0xff00 && code <= 0xffef)
    );
  }

  function isListStart(line) {
    return /^(?:\d{1,3}[.、)）]\s+|[-•*]\s+)/.test(line);
  }

  function joinLinesSmart(lines) {
    let result = '';
    for (let i = 0; i < lines.length; i += 1) {
      const part = lines[i].trim();
      if (!part) continue;
      if (!result) {
        result = part;
        continue;
      }
      const prevChar = result[result.length - 1];
      const nextChar = part[0];
      if (isCJKChar(prevChar) && isCJKChar(nextChar)) {
        result += part;
      } else if (prevChar === '-' && /[A-Za-z]/.test(nextChar)) {
        result = result.slice(0, -1) + part;
      } else {
        result += ' ' + part;
      }
    }
    return result;
  }

  function splitGluedNumberedItems(paragraph) {
    // Split mid-paragraph numbered items like "...灵感。 3. 在 Google Meet..." or "...foo. 2. Bar"
    const normalized = paragraph
      .replace(/([。！？.!?；;：:])\s*(?=\d{1,3}[.、]\s+)/g, '$1\n')
      .replace(/([^\s\d])\s+(?=\d{1,3}\.\s+[\u4e00-\u9fffA-Za-z])/g, '$1\n');
    return normalized
      .split('\n')
      .map((item) => item.trim())
      .filter(Boolean);
  }

  function formatParagraphs(raw) {
    if (!raw || typeof raw !== 'string') return [];
    const normalized = raw.replace(/\r\n?/g, '\n').trim();
    if (!normalized) return [];

    const rawBlocks = normalized.split(/\n\s*\n+/);
    const paragraphs = [];

    for (const block of rawBlocks) {
      const lines = block
        .split('\n')
        .map((line) => line.trim())
        .filter(Boolean);

      let buffer = [];
      for (const line of lines) {
        if (isListStart(line) && buffer.length > 0) {
          const joined = joinLinesSmart(buffer);
          paragraphs.push(...splitGluedNumberedItems(joined));
          buffer = [line];
        } else {
          buffer.push(line);
        }
      }

      if (buffer.length > 0) {
        const joined = joinLinesSmart(buffer);
        paragraphs.push(...splitGluedNumberedItems(joined));
      }
    }

    return paragraphs.filter(Boolean);
  }

  function cleanForCopy(raw, paragraphs) {
    const list = Array.isArray(paragraphs) && paragraphs.length > 0
      ? paragraphs
      : formatParagraphs(raw);
    return list.join('\n\n');
  }

  function updateFadeMask() {
    if (!bodyEl) return;
    const isOverflowing = bodyEl.scrollHeight > bodyEl.clientHeight + 2;
    const isAtBottom = bodyEl.scrollTop + bodyEl.clientHeight >= bodyEl.scrollHeight - 2;
    bodyEl.classList.toggle('has-bottom-fade', isOverflowing && !isAtBottom);
  }

  function reportHeight(force = false) {
    if (!panelEl) return;
    const rect = panelEl.getBoundingClientRect();
    const totalHeight = Math.ceil(rect.height) + BODY_PADDING_TOP + BODY_PADDING_BOTTOM;
    if (force || Math.abs(totalHeight - lastReportedHeight) >= 2) {
      lastReportedHeight = totalHeight;
      postToHost({
        type: 'resize',
        panelHeight: Math.ceil(rect.height),
        totalHeight
      });
    }
  }

  function scheduleLayoutSync(forceHeight = false) {
    window.requestAnimationFrame(() => {
      updateFadeMask();
      reportHeight(forceHeight);
    });
  }

  function setSourceText(text) {
    currentSourceText = typeof text === 'string' ? text.trim() : '';
    const singleLinePreview = currentSourceText.replace(/\s+/g, ' ').trim();
    sourceTextEl.textContent = isSourceExpanded ? currentSourceText : singleLinePreview;
    sourceWrapEl.classList.toggle('is-hidden', currentSourceText.length === 0);
  }

  function setSourceExpanded(expanded) {
    isSourceExpanded = Boolean(expanded);
    sourceToggleBtn.setAttribute('aria-expanded', isSourceExpanded ? 'true' : 'false');
    sourceTextEl.classList.toggle('is-clamped', !isSourceExpanded);
    if (isSourceExpanded) {
      sourceTextEl.textContent = currentSourceText;
    } else {
      sourceTextEl.textContent = currentSourceText.replace(/\s+/g, ' ').trim();
      sourceTextEl.scrollTop = 0;
    }
    scheduleLayoutSync(true);
  }

  function setPinned(pinned, options = {}) {
    const { notify = false } = options;
    isPinned = Boolean(pinned);
    pinBtn.classList.toggle('is-active', isPinned);
    pinBtn.setAttribute('aria-pressed', isPinned ? 'true' : 'false');
    if (notify) {
      postToHost({ type: 'pinChanged', pinned: isPinned });
    }
  }

  function setCopyEnabled(enabled) {
    copyBtn.disabled = !enabled;
    copyBtn.classList.toggle('is-disabled', !enabled);
    if (!enabled) {
      setCopiedState(false);
    }
  }

  function setCopiedState(copied, autoReset = false) {
    if (copyTimer) {
      window.clearTimeout(copyTimer);
      copyTimer = null;
    }
    copyBtn.classList.toggle('is-copied', Boolean(copied));
    copyLabelEl.textContent = copied ? '已复制' : '复制译文';

    if (copied && autoReset) {
      copyTimer = window.setTimeout(() => {
        copyBtn.classList.remove('is-copied');
        copyLabelEl.textContent = '复制译文';
        copyTimer = null;
      }, COPY_FEEDBACK_MS);
    }
  }

  function formatElapsedMeta(elapsedSeconds, options = {}) {
    const { loading = false, fromCache = false, failed = false } = options;
    if (loading) {
      if (typeof elapsedSeconds === 'number' && elapsedSeconds >= 0.1) {
        return `翻译中 · ${elapsedSeconds.toFixed(1)}s · Esc 关闭`;
      }
      return '翻译中 · Esc 关闭';
    }
    if (failed) {
      if (typeof elapsedSeconds === 'number' && elapsedSeconds >= 0.1) {
        return `翻译失败 · ${elapsedSeconds.toFixed(1)}s · Esc 关闭`;
      }
      return '翻译失败 · Esc 关闭';
    }
    if (fromCache) {
      return '已缓存 · Esc 关闭';
    }
    const seconds = typeof elapsedSeconds === 'number' && Number.isFinite(elapsedSeconds)
      ? Math.max(0.1, elapsedSeconds)
      : 0.1;
    return `${seconds.toFixed(1)}s · Esc 关闭`;
  }

  function renderParagraphs(paragraphs, streaming = false) {
    bodyEl.innerHTML = '';
    const items = Array.isArray(paragraphs) && paragraphs.length > 0 ? paragraphs : [];
    const frag = document.createDocumentFragment();

    items.forEach((para, idx) => {
      const p = document.createElement('p');
      p.textContent = para;
      if (streaming && idx === items.length - 1) {
        const dot = document.createElement('span');
        dot.className = 'streaming-dot';
        dot.setAttribute('aria-hidden', 'true');
        p.appendChild(dot);
      }
      frag.appendChild(p);
    });

    bodyEl.appendChild(frag);
  }

  function renderSkeleton() {
    bodyEl.innerHTML = '';
    const stack = document.createElement('div');
    stack.className = 'skeleton-stack';
    stack.setAttribute('aria-label', '正在翻译');
    for (let i = 0; i < 3; i += 1) {
      const bar = document.createElement('div');
      bar.className = 'skeleton-bar';
      stack.appendChild(bar);
    }
    bodyEl.appendChild(stack);
  }

  function setLoading(payload = {}) {
    if (typeof payload.sourceText === 'string') {
      setSourceExpanded(false);
      setSourceText(payload.sourceText);
    }
    currentTranslationText = '';
    currentCopyText = '';
    bodyEl.scrollTop = 0;
    renderSkeleton();
    metaTextEl.textContent = formatElapsedMeta(payload.elapsedSeconds, { loading: true });
    setCopyEnabled(false);
    scheduleLayoutSync(true);
  }

  function setStreaming(payload = {}) {
    if (typeof payload.sourceText === 'string') {
      setSourceText(payload.sourceText);
    }
    const raw = typeof payload.text === 'string' ? payload.text : '';
    currentTranslationText = raw;
    const paragraphs = Array.isArray(payload.paragraphs) && payload.paragraphs.length > 0
      ? payload.paragraphs
      : formatParagraphs(raw);

    if (paragraphs.length === 0) {
      renderSkeleton();
    } else {
      renderParagraphs(paragraphs, true);
    }

    currentCopyText = cleanForCopy(raw, paragraphs);
    metaTextEl.textContent = formatElapsedMeta(payload.elapsedSeconds, { loading: true });
    setCopyEnabled(false);
    scheduleLayoutSync(false);
  }

  function setResult(payload = {}) {
    if (typeof payload.sourceText === 'string') {
      setSourceText(payload.sourceText);
    }
    const raw = typeof payload.text === 'string' ? payload.text : '';
    currentTranslationText = raw;
    const paragraphs = Array.isArray(payload.paragraphs) && payload.paragraphs.length > 0
      ? payload.paragraphs
      : formatParagraphs(raw);

    renderParagraphs(paragraphs, false);
    currentCopyText = cleanForCopy(raw, paragraphs);
    metaTextEl.textContent = formatElapsedMeta(payload.elapsedSeconds, {
      fromCache: Boolean(payload.fromCache)
    });
    setCopyEnabled(currentCopyText.length > 0);
    setCopiedState(false);
    scheduleLayoutSync(true);
  }

  function setError(payload = {}) {
    if (typeof payload.sourceText === 'string') {
      setSourceText(payload.sourceText);
    }
    currentTranslationText = '';
    currentCopyText = '';
    bodyEl.innerHTML = '';
    bodyEl.scrollTop = 0;

    const card = document.createElement('div');
    card.className = 'error-card';

    const msg = document.createElement('p');
    msg.className = 'error-message';
    msg.textContent = (typeof payload.message === 'string' && payload.message.trim())
      ? payload.message.trim()
      : '翻译服务暂时不可用，请稍后重试。';

    const actions = document.createElement('div');
    actions.className = 'error-actions';

    const retryBtn = document.createElement('button');
    retryBtn.type = 'button';
    retryBtn.className = 'retry-btn';
    retryBtn.textContent = '重试';
    retryBtn.addEventListener('click', () => {
      postToHost({ type: 'retry' });
    });

    actions.appendChild(retryBtn);
    card.appendChild(msg);
    card.appendChild(actions);
    bodyEl.appendChild(card);

    metaTextEl.textContent = formatElapsedMeta(payload.elapsedSeconds, { failed: true });
    setCopyEnabled(false);
    scheduleLayoutSync(true);
  }

  function handleCopyClick() {
    if (copyBtn.disabled || !currentCopyText) return;
    postToHost({ type: 'copy', text: currentCopyText });
    if (navigator.clipboard && typeof navigator.clipboard.writeText === 'function') {
      navigator.clipboard.writeText(currentCopyText).catch(() => {});
    }
    setCopiedState(true, true);
  }

  // Event Listeners
  themeBtn.addEventListener('click', () => {
    toggleTheme();
  });

  pinBtn.addEventListener('click', () => {
    setPinned(!isPinned, { notify: true });
  });

  closeBtn.addEventListener('click', () => {
    postToHost({ type: 'close' });
  });

  sourceToggleBtn.addEventListener('click', () => {
    setSourceExpanded(!isSourceExpanded);
  });

  copyBtn.addEventListener('click', handleCopyClick);

  bodyEl.addEventListener('scroll', () => {
    updateFadeMask();
  }, { passive: true });

  // Pointer drag bridge on empty header area
  headerEl.addEventListener('pointerdown', (event) => {
    if (event.button !== 0) return;
    if (event.target.closest('button, .header-actions, .lang-pill')) return;
    isDragging = true;
    headerEl.classList.add('is-dragging');
    if (typeof headerEl.setPointerCapture === 'function') {
      try {
        headerEl.setPointerCapture(event.pointerId);
      } catch (_) {}
    }
    postToHost({ type: 'dragStart' });
    event.preventDefault();
  });

  window.addEventListener('pointermove', () => {
    if (!isDragging) return;
    postToHost({ type: 'dragMove' });
  });

  function endDrag() {
    if (!isDragging) return;
    isDragging = false;
    headerEl.classList.remove('is-dragging');
    postToHost({ type: 'dragEnd' });
  }

  window.addEventListener('pointerup', endDrag);
  window.addEventListener('pointercancel', endDrag);

  window.addEventListener('keydown', (event) => {
    if (event.key === 'Escape') {
      event.preventDefault();
      postToHost({ type: 'close' });
    }
  });

  if (typeof ResizeObserver !== 'undefined') {
    const ro = new ResizeObserver(() => {
      updateFadeMask();
      reportHeight(false);
    });
    ro.observe(panelEl);
  }

  initTheme();
  scheduleLayoutSync(true);

  window.TranslateBotUI = {
    setTheme(preference) {
      applyTheme(preference, { persist: true, notify: false });
    },
    toggleTheme,
    setPinned(pinned) {
      setPinned(pinned, { notify: false });
    },
    setSourceExpanded,
    setLoading,
    setStreaming,
    setResult,
    setError,
    setCopiedState(copied) {
      setCopiedState(Boolean(copied), false);
    },
    formatParagraphs,
    getMetrics() {
      const rect = panelEl.getBoundingClientRect();
      return {
        panelWidth: Math.ceil(rect.width),
        panelHeight: Math.ceil(rect.height),
        totalWidth: 436,
        totalHeight: Math.ceil(rect.height) + BODY_PADDING_TOP + BODY_PADDING_BOTTOM,
        scrollHeight: bodyEl.scrollHeight,
        clientHeight: bodyEl.clientHeight,
        isOverflowing: bodyEl.scrollHeight > bodyEl.clientHeight + 2,
        theme: getEffectiveTheme(),
        isPinned,
        isSourceExpanded
      };
    }
  };
})();
