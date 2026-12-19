(() => {
  const root = document.documentElement;
  const sysReduced = window.matchMedia('(prefers-reduced-motion: reduce)').matches;
  const STORAGE_KEY = 'swai_site_fx_v1';

  const DEFAULT_FX = {
    motion: sysReduced ? 'minimal' : 'standard',
    accent: 'ocean',
    spotlight: !sysReduced,
    particles: !sysReduced,
    autoplay: !sysReduced
  };

  const loadFx = () => {
    try {
      const raw = localStorage.getItem(STORAGE_KEY);
      if (!raw) return { ...DEFAULT_FX };
      const parsed = JSON.parse(raw);
      return {
        motion: ['minimal', 'standard', 'vivid'].includes(parsed.motion) ? parsed.motion : DEFAULT_FX.motion,
        accent: ['ocean', 'nebula', 'emerald'].includes(parsed.accent) ? parsed.accent : DEFAULT_FX.accent,
        spotlight: typeof parsed.spotlight === 'boolean' ? parsed.spotlight : DEFAULT_FX.spotlight,
        particles: typeof parsed.particles === 'boolean' ? parsed.particles : DEFAULT_FX.particles,
        autoplay: typeof parsed.autoplay === 'boolean' ? parsed.autoplay : DEFAULT_FX.autoplay
      };
    } catch (_err) {
      return { ...DEFAULT_FX };
    }
  };

  const fx = loadFx();
  const saveFx = () => {
    try {
      localStorage.setItem(STORAGE_KEY, JSON.stringify(fx));
    } catch (_err) {}
  };

  const getMotionFactor = () => {
    if (fx.motion === 'minimal') return 0;
    if (fx.motion === 'vivid') return 1.55;
    return 1;
  };

  const ACCENT_RGB = {
    ocean: { line: '56, 189, 248', dot: '125, 211, 252' },
    nebula: { line: '192, 132, 252', dot: '232, 121, 249' },
    emerald: { line: '52, 211, 153', dot: '110, 231, 183' }
  };

  // ==================== 1. FX Settings Panel ====================
  const fxTrigger = document.getElementById('fx-trigger');
  const fxPanel = document.getElementById('fx-panel');
  const fxClose = document.getElementById('fx-close');
  const fxReset = document.getElementById('fx-reset');
  const motionBtns = document.querySelectorAll('[data-fx-motion]');
  const accentBtns = document.querySelectorAll('[data-fx-accent]');
  const toggleSpotlight = document.getElementById('fx-toggle-spotlight');
  const toggleParticles = document.getElementById('fx-toggle-particles');
  const toggleAutoplay = document.getElementById('fx-toggle-autoplay');

  let onFxChangeCallbacks = [];
  const notifyFxChange = () => onFxChangeCallbacks.forEach((fn) => fn());

  const applyFxToDom = () => {
    root.dataset.motion = fx.motion;
    root.dataset.accent = fx.accent;
    root.dataset.spotlight = fx.spotlight ? 'on' : 'off';
    root.dataset.particles = fx.particles ? 'on' : 'off';

    motionBtns.forEach((btn) => btn.setAttribute('aria-pressed', String(btn.dataset.fxMotion === fx.motion)));
    accentBtns.forEach((btn) => btn.setAttribute('aria-pressed', String(btn.dataset.fxAccent === fx.accent)));
    if (toggleSpotlight) toggleSpotlight.checked = fx.spotlight;
    if (toggleParticles) toggleParticles.checked = fx.particles;
    if (toggleAutoplay) toggleAutoplay.checked = fx.autoplay;

    if (fx.motion === 'minimal') {
      document.querySelectorAll('.reveal.is-pending').forEach((el) => el.classList.remove('is-pending'));
    }

    saveFx();
    notifyFxChange();
  };

  const setPanelOpen = (open) => {
    if (!fxPanel || !fxTrigger) return;
    fxPanel.hidden = !open;
    fxTrigger.setAttribute('aria-expanded', String(open));
  };

  if (fxTrigger && fxPanel) {
    fxTrigger.addEventListener('click', (e) => {
      e.stopPropagation();
      setPanelOpen(fxPanel.hidden);
    });
    if (fxClose) fxClose.addEventListener('click', () => setPanelOpen(false));
    document.addEventListener('click', (e) => {
      if (!fxPanel.hidden && !fxPanel.contains(e.target) && !fxTrigger.contains(e.target)) {
        setPanelOpen(false);
      }
    });
    document.addEventListener('keydown', (e) => {
      if (e.key === 'Escape' && !fxPanel.hidden) setPanelOpen(false);
    });
  }

  motionBtns.forEach((btn) => {
    btn.addEventListener('click', () => {
      fx.motion = btn.dataset.fxMotion;
      applyFxToDom();
    });
  });

  accentBtns.forEach((btn) => {
    btn.addEventListener('click', () => {
      fx.accent = btn.dataset.fxAccent;
      applyFxToDom();
    });
  });

  if (toggleSpotlight) {
    toggleSpotlight.addEventListener('change', () => {
      fx.spotlight = toggleSpotlight.checked;
      applyFxToDom();
    });
  }
  if (toggleParticles) {
    toggleParticles.addEventListener('change', () => {
      fx.particles = toggleParticles.checked;
      applyFxToDom();
    });
  }
  if (toggleAutoplay) {
    toggleAutoplay.addEventListener('change', () => {
      fx.autoplay = toggleAutoplay.checked;
      applyFxToDom();
    });
  }
  if (fxReset) {
    fxReset.addEventListener('click', () => {
      Object.assign(fx, DEFAULT_FX);
      applyFxToDom();
    });
  }

  // ==================== 2. Header Scroll & Progress Bar ====================
  const header = document.getElementById('site-header');
  const progressBar = document.getElementById('scroll-progress');
  const navToggle = document.getElementById('nav-toggle');
  const navLinks = document.getElementById('primary-nav');

  const onScroll = () => {
    const y = window.scrollY;
    if (header) header.classList.toggle('is-scrolled', y > 10);
    if (progressBar) {
      const maxScroll = Math.max(1, document.documentElement.scrollHeight - window.innerHeight);
      progressBar.style.transform = `scaleX(${Math.min(1, y / maxScroll).toFixed(4)})`;
    }
  };
  onScroll();
  window.addEventListener('scroll', onScroll, { passive: true });

  if (navToggle && navLinks) {
    navToggle.addEventListener('click', () => {
      const expanded = navToggle.getAttribute('aria-expanded') === 'true';
      navToggle.setAttribute('aria-expanded', String(!expanded));
      navLinks.classList.toggle('is-open', !expanded);
    });
    navLinks.querySelectorAll('a').forEach((link) => {
      link.addEventListener('click', () => {
        navToggle.setAttribute('aria-expanded', 'false');
        navLinks.classList.remove('is-open');
      });
    });
  }

  // ==================== 3. Cursor Aura, Spotlight & Magnetic Buttons ====================
  const cursorAura = document.getElementById('cursor-aura');
  const spotlightCards = document.querySelectorAll('.spotlight-card');
  const tiltCards = document.querySelectorAll('.tilt-card');
  const magnetics = document.querySelectorAll('.magnetic');

  window.addEventListener(
    'pointermove',
    (e) => {
      if (cursorAura && fx.spotlight && fx.motion !== 'minimal') {
        cursorAura.classList.add('is-visible');
        cursorAura.style.transform = `translate3d(${(e.clientX - 210).toFixed(1)}px, ${(e.clientY - 210).toFixed(1)}px, 0)`;
      }
    },
    { passive: true }
  );

  spotlightCards.forEach((card) => {
    card.addEventListener(
      'pointermove',
      (e) => {
        if (!fx.spotlight) return;
        const rect = card.getBoundingClientRect();
        card.style.setProperty('--mx', `${(e.clientX - rect.left).toFixed(1)}px`);
        card.style.setProperty('--my', `${(e.clientY - rect.top).toFixed(1)}px`);
      },
      { passive: true }
    );
  });

  tiltCards.forEach((card) => {
    card.addEventListener(
      'pointermove',
      (e) => {
        const factor = getMotionFactor();
        if (factor === 0) return;
        const rect = card.getBoundingClientRect();
        const nx = (e.clientX - rect.left) / rect.width - 0.5;
        const ny = (e.clientY - rect.top) / rect.height - 0.5;
        const maxDeg = card.id === 'arch-card-3d' ? 3.5 * factor : 6 * factor;
        card.style.transform = `perspective(1000px) rotateX(${(-ny * maxDeg).toFixed(2)}deg) rotateY(${(nx * maxDeg).toFixed(2)}deg) translateY(-2px)`;
      },
      { passive: true }
    );
    card.addEventListener('pointerleave', () => {
      card.style.transform = '';
    });
  });

  magnetics.forEach((btn) => {
    btn.addEventListener(
      'pointermove',
      (e) => {
        const factor = getMotionFactor();
        if (!fx.spotlight || factor === 0) return;
        const rect = btn.getBoundingClientRect();
        const dx = (e.clientX - (rect.left + rect.width / 2)) * 0.16 * factor;
        const dy = (e.clientY - (rect.top + rect.height / 2)) * 0.18 * factor;
        btn.style.transform = `translate3d(${dx.toFixed(1)}px, ${dy.toFixed(1)}px, 0)`;
      },
      { passive: true }
    );
    btn.addEventListener('pointerleave', () => {
      btn.style.transform = '';
    });
  });

  // ==================== 4. Interactive 3D Starfield Canvas ====================
  const canvas = document.getElementById('hero-canvas');
  if (canvas && canvas.getContext) {
    const ctx = canvas.getContext('2d');
    let width = 0;
    let height = 0;
    let pointerX = 0;
    let pointerY = 0;
    let rafId = 0;
    const nodes = [];
    const ripples = [];

    const resize = () => {
      const dpr = Math.min(window.devicePixelRatio || 1, 2);
      width = canvas.clientWidth;
      height = canvas.clientHeight;
      canvas.width = Math.max(1, Math.floor(width * dpr));
      canvas.height = Math.max(1, Math.floor(height * dpr));
      ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    };

    const initNodes = () => {
      nodes.length = 0;
      const count = 56;
      for (let i = 0; i < count; i++) {
        nodes.push({
          x: (Math.random() - 0.5) * 1.65,
          y: (Math.random() - 0.5) * 1.45,
          z: Math.random() * 1.5 + 0.3,
          vx: (Math.random() - 0.5) * 0.00045,
          vy: (Math.random() - 0.5) * 0.00045
        });
      }
    };

    const drawFrame = () => {
      rafId = 0;
      ctx.clearRect(0, 0, width, height);
      if (!fx.particles) return;

      const factor = getMotionFactor();
      const palette = ACCENT_RGB[fx.accent] || ACCENT_RGB.ocean;
      const cx = width * 0.5;
      const cy = height * 0.44;
      const scale = Math.min(width, height) * 0.74;
      const projected = [];

      for (let i = 0; i < nodes.length; i++) {
        const n = nodes[i];
        if (factor > 0) {
          n.x += n.vx * factor;
          n.y += n.vy * factor;
          if (n.x > 0.9 || n.x < -0.9) n.vx *= -1;
          if (n.y > 0.8 || n.y < -0.8) n.vy *= -1;
        }
        const depth = 1 / n.z;
        const px = cx + (n.x + pointerX * 0.09 * depth * factor) * scale * depth;
        const py = cy + (n.y + pointerY * 0.06 * depth * factor) * scale * depth;
        const r = Math.max(1.1, Math.min(2.8, 1.85 * depth));
        projected.push({ px, py, r, depth });
      }

      const linkDist = fx.motion === 'vivid' ? 168 : 142;
      for (let i = 0; i < projected.length; i++) {
        const a = projected[i];
        for (let j = i + 1; j < projected.length; j++) {
          const b = projected[j];
          const dist = Math.hypot(a.px - b.px, a.py - b.py);
          if (dist < linkDist) {
            const alpha = (1 - dist / linkDist) * (fx.motion === 'vivid' ? 0.22 : 0.15);
            ctx.strokeStyle = `rgba(${palette.line}, ${alpha.toFixed(3)})`;
            ctx.lineWidth = 1;
            ctx.beginPath();
            ctx.moveTo(a.px, a.py);
            ctx.lineTo(b.px, b.py);
            ctx.stroke();
          }
        }
      }

      for (let i = 0; i < projected.length; i++) {
        const p = projected[i];
        ctx.fillStyle = `rgba(${palette.dot}, ${Math.min(0.8, 0.28 * p.depth).toFixed(3)})`;
        ctx.beginPath();
        ctx.arc(p.px, p.py, p.r, 0, Math.PI * 2);
        ctx.fill();
      }

      for (let i = ripples.length - 1; i >= 0; i--) {
        const rp = ripples[i];
        rp.r += 4.2 * Math.max(0.6, factor);
        rp.alpha *= 0.93;
        if (rp.alpha < 0.015) {
          ripples.splice(i, 1);
          continue;
        }
        ctx.strokeStyle = `rgba(${palette.line}, ${rp.alpha.toFixed(3)})`;
        ctx.lineWidth = 1.4;
        ctx.beginPath();
        ctx.arc(rp.x, rp.y, rp.r, 0, Math.PI * 2);
        ctx.stroke();
      }

      if (factor > 0) {
        rafId = requestAnimationFrame(drawFrame);
      }
    };

    const restartCanvas = () => {
      if (rafId) cancelAnimationFrame(rafId);
      rafId = 0;
      drawFrame();
    };

    resize();
    initNodes();
    window.addEventListener('resize', () => {
      resize();
      if (getMotionFactor() === 0) drawFrame();
    }, { passive: true });

    window.addEventListener(
      'pointermove',
      (e) => {
        pointerX = (e.clientX / Math.max(1, window.innerWidth) - 0.5) * 2;
        pointerY = (e.clientY / Math.max(1, window.innerHeight) - 0.5) * 2;
      },
      { passive: true }
    );

    const heroEl = document.querySelector('.hero');
    if (heroEl) {
      heroEl.addEventListener('click', (e) => {
        if (!fx.particles || getMotionFactor() === 0) return;
        const rect = canvas.getBoundingClientRect();
        ripples.push({ x: e.clientX - rect.left, y: e.clientY - rect.top, r: 8, alpha: 0.45 });
      });
    }

    onFxChangeCallbacks.push(restartCanvas);
  }

  // ==================== 5. 3D Phone Deck ====================
  const phoneScene = document.getElementById('phone-scene');
  const phoneRig = document.getElementById('phone-rig');
  const deckTabs = document.querySelectorAll('[data-deck-index]');
  const deckCards = document.querySelectorAll('[data-deck-card]');
  const deckPrev = document.getElementById('deck-prev');
  const deckNext = document.getElementById('deck-next');
  const DECK_COUNT = deckCards.length;
  let activeDeck = 0;
  let deckTimer = 0;

  const renderDeck = (index) => {
    activeDeck = ((index % DECK_COUNT) + DECK_COUNT) % DECK_COUNT;
    deckTabs.forEach((btn) => {
      btn.setAttribute('aria-selected', String(Number(btn.dataset.deckIndex) === activeDeck));
    });
    deckCards.forEach((card) => {
      const idx = Number(card.dataset.deckCard);
      let diff = (idx - activeDeck + DECK_COUNT) % DECK_COUNT;
      if (diff === DECK_COUNT - 1) diff = -1;
      card.dataset.pos = String(diff);
    });
  };

  const resetDeckTimer = () => {
    if (deckTimer) clearInterval(deckTimer);
    deckTimer = 0;
    if (fx.autoplay && fx.motion !== 'minimal' && DECK_COUNT > 1) {
      deckTimer = window.setInterval(() => renderDeck(activeDeck + 1), 4600);
    }
  };

  deckTabs.forEach((btn) => {
    btn.addEventListener('click', () => {
      renderDeck(Number(btn.dataset.deckIndex));
      resetDeckTimer();
    });
  });

  deckCards.forEach((card) => {
    card.addEventListener('click', () => {
      renderDeck(Number(card.dataset.deckCard));
      resetDeckTimer();
    });
  });

  if (deckPrev) {
    deckPrev.addEventListener('click', () => {
      renderDeck(activeDeck - 1);
      resetDeckTimer();
    });
  }
  if (deckNext) {
    deckNext.addEventListener('click', () => {
      renderDeck(activeDeck + 1);
      resetDeckTimer();
    });
  }

  if (phoneScene) {
    phoneScene.addEventListener('keydown', (e) => {
      if (e.key === 'ArrowLeft') {
        renderDeck(activeDeck - 1);
        resetDeckTimer();
      } else if (e.key === 'ArrowRight') {
        renderDeck(activeDeck + 1);
        resetDeckTimer();
      }
    });
    let touchStartX = 0;
    phoneScene.addEventListener(
      'touchstart',
      (e) => {
        if (e.touches && e.touches.length === 1) touchStartX = e.touches[0].clientX;
      },
      { passive: true }
    );
    phoneScene.addEventListener(
      'touchend',
      (e) => {
        if (!e.changedTouches || e.changedTouches.length === 0) return;
        const dx = e.changedTouches[0].clientX - touchStartX;
        if (Math.abs(dx) > 40) {
          renderDeck(activeDeck + (dx < 0 ? 1 : -1));
          resetDeckTimer();
        }
      },
      { passive: true }
    );
    phoneScene.addEventListener(
      'pointermove',
      (e) => {
        const factor = getMotionFactor();
        if (!phoneRig || factor === 0) return;
        const rect = phoneScene.getBoundingClientRect();
        const nx = (e.clientX - rect.left) / rect.width - 0.5;
        const ny = (e.clientY - rect.top) / rect.height - 0.5;
        phoneRig.style.transform = `rotateX(${(-ny * 10 * factor).toFixed(2)}deg) rotateY(${(nx * 14 * factor).toFixed(2)}deg)`;
      },
      { passive: true }
    );
    phoneScene.addEventListener('pointerleave', () => {
      if (phoneRig) phoneRig.style.transform = 'rotateX(0deg) rotateY(0deg)';
    });
  }

  renderDeck(0);
  onFxChangeCallbacks.push(resetDeckTimer);

  // ==================== 6. Live Use Cases Simulator ====================
  const casesData = {
    music: {
      prompt: '“打开汽水音乐，搜索晴天并播放”',
      tag: 'UID 2000 · UI 自动化',
      meta: '端侧本地执行，零云端录屏',
      steps: [
        ['拉起汽水音乐', 'launch_app'],
        ['定位搜索并输入', 'swai_ui'],
        ['选中曲目播放', 'find_and_click']
      ],
      link: 'https://xhslink.cn/o/7VVzIQj4GAK',
      linkText: '观看真机实测视频 →'
    },
    ads: {
      prompt: '“帮我把汽水音乐的广告看完，领会员”',
      tag: 'Jev S1 · 多模态视觉闭环',
      meta: '自动识别倒计时与关闭按钮',
      steps: [
        ['进入福利页', 'swai_ui'],
        ['识别广告倒计时', 'jev_decide'],
        ['循环关闭领奖', 'assert_state']
      ],
      link: 'https://xhslink.cn/o/A69fqmdlujV',
      linkText: '观看真机实测视频 →'
    },
    calendar: {
      prompt: '“查明天下午日程，3 点加个评审提醒”',
      tag: 'Calendar Kit · 原生直连',
      meta: '免切 App 直接读写系统日历',
      steps: [
        ['读取明日日程', 'query_events'],
        ['检测时段冲突', 'hmos_service'],
        ['写入系统提醒', 'add_event']
      ],
      link: '',
      linkText: ''
    },
    files: {
      prompt: '“把报告存进系统文档，再看相册最新截图”',
      tag: 'PublicFileTool · 文件与图库',
      meta: '直通系统 Download / Documents / 图库',
      steps: [
        ['导出系统文档', 'export_file'],
        ['索引最新截图', 'hmos_service'],
        ['多模态读图回复', 'capture_screen']
      ],
      link: '',
      linkText: ''
    },
    xhs: {
      prompt: '“把今天开发记录整理成小红书发出去”',
      tag: 'DSH + swai_ui · 内容发布',
      meta: '本地草稿生成与自动化填图发帖',
      steps: [
        ['提炼图文标签', 'DSH'],
        ['拉起选图填写', 'swai_ui'],
        ['校验排版发布', 'confirm_required']
      ],
      link: '',
      linkText: ''
    },
    wechat: {
      prompt: '“把这篇技术文章排版好，存到公众号草稿箱”',
      tag: 'ArkWeb CDP · 持久化登录态',
      meta: '内置浏览器复用 Cookie 免重复扫码',
      steps: [
        ['Markdown 排版', 'wechat_render'],
        ['复用登录态打开', 'cdp-driver'],
        ['写入后台草稿箱', 'wechat_post_draft']
      ],
      link: '',
      linkText: ''
    }
  };

  const caseKeys = Object.keys(casesData);
  const caseTabs = document.querySelectorAll('[data-case]');
  const casePrompt = document.getElementById('case-prompt');
  const caseTag = document.getElementById('case-tag');
  const caseMeta = document.getElementById('case-meta');
  const caseTimeline = document.getElementById('case-timeline');
  const caseFoot = document.getElementById('case-foot');
  const capsuleText = document.getElementById('capsule-text');
  const progressFill = document.getElementById('sim-progress-fill');

  let currentCaseKey = 'music';
  let activeStepIdx = 0;
  let stepTimer = 0;

  const updateStepHighlight = () => {
    if (!caseTimeline) return;
    const items = caseTimeline.querySelectorAll('li');
    const data = casesData[currentCaseKey];
    items.forEach((li, i) => {
      li.classList.toggle('is-active', i === activeStepIdx);
      li.classList.toggle('is-done', i < activeStepIdx);
    });
    if (progressFill) {
      progressFill.style.width = `${Math.round(((activeStepIdx + 1) / Math.max(1, items.length)) * 100)}%`;
    }
    if (capsuleText && data && data.steps[activeStepIdx]) {
      capsuleText.textContent = `思考胶囊 · ${data.steps[activeStepIdx][0]}`;
    }
  };

  const restartStepLoop = () => {
    if (stepTimer) clearInterval(stepTimer);
    stepTimer = 0;
    if (fx.motion === 'minimal') {
      activeStepIdx = 2;
      updateStepHighlight();
      return;
    }
    const intervalMs = fx.motion === 'vivid' ? 1400 : 1900;
    stepTimer = window.setInterval(() => {
      activeStepIdx++;
      if (activeStepIdx >= 3) {
        if (fx.autoplay) {
          const nextIdx = (caseKeys.indexOf(currentCaseKey) + 1) % caseKeys.length;
          setCase(caseKeys[nextIdx], false);
          return;
        }
        activeStepIdx = 0;
      }
      updateStepHighlight();
    }, intervalMs);
  };

  const setCase = (key, manual = true) => {
    const item = casesData[key];
    if (!item) return;
    currentCaseKey = key;
    activeStepIdx = 0;

    caseTabs.forEach((btn) => btn.setAttribute('aria-selected', String(btn.dataset.case === key)));
    if (casePrompt) {
      casePrompt.classList.add('is-switching');
      setTimeout(() => {
        casePrompt.textContent = item.prompt;
        casePrompt.classList.remove('is-switching');
      }, fx.motion === 'minimal' ? 0 : 110);
    }
    if (caseTag) caseTag.textContent = item.tag;
    if (caseMeta) caseMeta.textContent = item.meta;
    if (caseTimeline) {
      caseTimeline.innerHTML = item.steps
        .map(
          ([title, chip], i) =>
            `<li class="${i === 0 ? 'is-active' : ''}"><span class="sim-step-idx">0${i + 1}</span><strong>${title}</strong><span class="sim-step-chip">${chip}</span></li>`
        )
        .join('');
    }
    if (caseFoot) {
      caseFoot.innerHTML = item.link
        ? `<a class="case-video-link" href="${item.link}" target="_blank" rel="noopener noreferrer">${item.linkText}</a>`
        : '';
    }
    updateStepHighlight();
    if (manual) restartStepLoop();
  };

  caseTabs.forEach((btn) => btn.addEventListener('click', () => setCase(btn.dataset.case, true)));
  onFxChangeCallbacks.push(restartStepLoop);

  // ==================== 7. Interactive 3-Layer Architecture Highlight ====================
  const archLayers = {
    all: ['单进程闭环 · 敏感数据不离机', 'ArkUI 外壳、进程内 DSH + Jev 与 6 大鸿蒙特权工具本地协同'],
    ui: ['UI 交互层 · ArkUI Stage Shell', 'DSH WebUI 直编、侧滑浏览器/画中画、实况窗思考胶囊与 xterm WebGL 终端'],
    runtime: ['核心运行时 · DSH + Jev + 离线沙箱', 'libnode.so、15 个统一插件、Jev System One、CPython 3.13 / V8 与 swai_ui SDK'],
    system: ['特权工具与系统底座 · 6 Privileged Tools', 'ToolRegistry.executeRaw() 收口 HDC、UI/OCR、Calendar/Files Kit 与原生 SSH-2.0']
  };

  const archTabs = document.querySelectorAll('[data-arch-tab]');
  const archTitle = document.getElementById('arch-detail-title');
  const archDesc = document.getElementById('arch-detail-desc');
  const archCard = document.getElementById('arch-card-3d');

  archTabs.forEach((btn) => {
    btn.addEventListener('click', () => {
      const key = btn.dataset.archTab;
      const item = archLayers[key];
      if (!item) return;
      archTabs.forEach((t) => t.setAttribute('aria-selected', String(t === btn)));
      if (archCard) archCard.dataset.archFocus = key;
      if (archTitle) archTitle.textContent = item[0];
      if (archDesc) archDesc.textContent = item[1];
    });
  });

  // ==================== 8. Quick Start Tabs & Copy ====================
  const installTabs = document.querySelectorAll('[data-install-tab]');
  const paneHap = document.getElementById('install-pane-hap');
  const paneSource = document.getElementById('install-pane-source');

  installTabs.forEach((btn) => {
    btn.addEventListener('click', () => {
      const key = btn.dataset.installTab;
      installTabs.forEach((t) => t.setAttribute('aria-selected', String(t === btn)));
      if (paneHap) paneHap.hidden = key !== 'hap';
      if (paneSource) paneSource.hidden = key !== 'source';
    });
  });

  const copyBtn = document.getElementById('copy-cli-btn');
  const cliCode = document.getElementById('cli-code');
  if (copyBtn && cliCode) {
    copyBtn.addEventListener('click', async () => {
      const text = (cliCode.textContent || '').trim();
      try {
        await navigator.clipboard.writeText(text);
        copyBtn.textContent = '已复制 ✓';
        setTimeout(() => {
          copyBtn.textContent = '复制';
        }, 1600);
      } catch (_err) {
        copyBtn.textContent = '手动复制';
      }
    });
  }

  // ==================== 9. Scroll Reveal ====================
  if (fx.motion !== 'minimal' && 'IntersectionObserver' in window) {
    root.classList.add('js-ready');
    const reveals = document.querySelectorAll('.reveal');
    const io = new IntersectionObserver(
      (entries) => {
        entries.forEach((entry) => {
          if (entry.isIntersecting) {
            entry.target.classList.remove('is-pending');
            io.unobserve(entry.target);
          }
        });
      },
      { threshold: 0.08 }
    );
    reveals.forEach((el) => {
      const rect = el.getBoundingClientRect();
      if (rect.top > window.innerHeight * 0.94) {
        el.classList.add('is-pending');
        io.observe(el);
      }
    });
  }

  // ==================== 10. Auto-sync Latest Release ====================
  const navVerEl = document.getElementById('nav-release-version');
  const heroVerEl = document.getElementById('hero-release-version');
  const metaVerEl = document.getElementById('release-meta-version');
  const directBtn = document.getElementById('release-direct-download');

  const applyRelease = (tag, hapUrl) => {
    if (tag) {
      if (navVerEl) navVerEl.textContent = tag;
      if (heroVerEl) heroVerEl.textContent = tag;
      if (metaVerEl) metaVerEl.textContent = tag;
    }
    if (hapUrl && directBtn) {
      directBtn.href = hapUrl;
    }
  };

  if (typeof fetch === 'function') {
    fetch('version.json')
      .then((res) => (res.ok ? res.json() : null))
      .then((local) => {
        if (local && local.tag) applyRelease(local.tag, local.downloadUrl);
      })
      .catch(() => {});

    fetch('https://api.github.com/repos/shuwei-ai/swai/releases/latest', {
      headers: { Accept: 'application/vnd.github+json' }
    })
      .then((res) => (res.ok ? res.json() : null))
      .then((data) => {
        if (!data || typeof data.tag_name !== 'string' || !data.tag_name) return;
        let hapUrl = '';
        if (Array.isArray(data.assets)) {
          const isUsable = (a) => a && typeof a.name === 'string' && typeof a.browser_download_url === 'string';
          const hap =
            data.assets.find((a) => isUsable(a) && /^Swai-.*\.hap$/i.test(a.name)) ||
            data.assets.find((a) => isUsable(a) && a.name.endsWith('.hap'));
          if (hap) hapUrl = hap.browser_download_url;
        }
        applyRelease(data.tag_name, hapUrl);
      })
      .catch(() => {});
  }

  // Boot all reactive effects with persisted/default settings
  applyFxToDom();
})();
