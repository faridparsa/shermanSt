(function () {
  // 1. Pale '.'-only Atmosphere background (ported from Sherman St InteractiveDesktopBackgroundView)
  (function initAtmosphere() {
    const canvas = document.getElementById("atmosphere-canvas");
    if (!canvas) return;
    const ctx = canvas.getContext("2d");
    if (!ctx) return;

    const reducedMotion = window.matchMedia && window.matchMedia("(prefers-reduced-motion: reduce)").matches;
    const spacing = 18;
    const brushRadius = 180;
    const brushRadiusSq = brushRadius * brushRadius;
    const trailRadius = brushRadius * 0.85;
    const trailRadiusSq = trailRadius * trailRadius;
    const trailDecay = 0.95;
    const shockSpeed = 420;
    const bandWidth = 96;
    const shockDuration = 2.4;
    const waveSpeed = 0.78;

    const baseFont = '14px "SF Mono", ui-monospace, SFMono-Regular, Menlo, monospace';
    const shockFontMid = '700 18px "SF Mono", ui-monospace, SFMono-Regular, Menlo, monospace';
    const shockFontPeak = '700 22px "SF Mono", ui-monospace, SFMono-Regular, Menlo, monospace';

    let width = 0;
    let height = 0;
    let dpr = 1;
    let pointer = null;
    const trailSamples = [];
    const shockwaves = [];

    function resize() {
      dpr = Math.min(window.devicePixelRatio || 1, 2);
      width = window.innerWidth;
      height = window.innerHeight;
      canvas.width = Math.floor(width * dpr);
      canvas.height = Math.floor(height * dpr);
      canvas.style.width = width + "px";
      canvas.style.height = height + "px";
      ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
      if (reducedMotion) {
        drawFrame(0);
      }
    }

    function nowSec() {
      return performance.now() * 0.001;
    }

    window.addEventListener("resize", resize, { passive: true });

    if (!reducedMotion) {
      let lastTrailTime = 0;
      window.addEventListener("mousemove", (e) => {
        pointer = { x: e.clientX, y: e.clientY };
        const t = nowSec();
        if (t - lastTrailTime > 0.028) {
          lastTrailTime = t;
          trailSamples.push({ x: e.clientX, y: e.clientY, t });
          if (trailSamples.length > 28) trailSamples.shift();
        }
      }, { passive: true });

      window.addEventListener("mouseleave", () => {
        pointer = null;
      }, { passive: true });

      window.addEventListener("mousedown", (e) => {
        shockwaves.push({ x: e.clientX, y: e.clientY, t: nowSec() });
        if (shockwaves.length > 6) shockwaves.shift();
      }, { passive: true });

      window.addEventListener("touchstart", (e) => {
        if (!e.touches || !e.touches.length) return;
        const touch = e.touches[0];
        shockwaves.push({ x: touch.clientX, y: touch.clientY, t: nowSec() });
        if (shockwaves.length > 6) shockwaves.shift();
      }, { passive: true });
    }

    function drawFrame(tSec) {
      ctx.clearRect(0, 0, width, height);
      ctx.textAlign = "center";
      ctx.textBaseline = "middle";

      while (trailSamples.length && tSec - trailSamples[0].t > trailDecay) {
        trailSamples.shift();
      }
      while (shockwaves.length && tSec - shockwaves[0].t > shockDuration) {
        shockwaves.shift();
      }

      const cols = Math.ceil(width / spacing);
      const rows = Math.ceil(height / spacing);
      const startX = spacing * 0.5;
      const startY = spacing * 0.5;
      const phaseTime = tSec * waveSpeed;

      let currentFont = "";

      for (let row = 0; row < rows; row++) {
        const cy = startY + row * spacing;
        const ny = cy / 140.0;

        for (let col = 0; col < cols; col++) {
          const cx = startX + col * spacing;
          const nx = cx / 160.0;

          const waveA = Math.sin(nx * 1.45 + phaseTime * 0.85);
          const waveB = Math.cos(ny * 1.35 - phaseTime * 0.65);
          const waveC = Math.sin((nx + ny) * 0.95 + phaseTime * 0.45);
          const waveNorm = ((waveA + waveB + waveC) / 3.0 + 1.0) * 0.5;

          let alpha = 0.06 + waveNorm * 0.10;
          let hoverMix = 0.0;
          let shockBoost = 0.0;

          if (pointer) {
            const dx = cx - pointer.x;
            const dy = cy - pointer.y;
            const distSq = dx * dx + dy * dy;
            if (distSq < brushRadiusSq) {
              const falloff = 1.0 - Math.sqrt(distSq) / brushRadius;
              const quad = falloff * falloff;
              alpha += quad * 0.38;
              hoverMix = Math.max(hoverMix, quad);
            }
          }

          for (let i = 0; i < trailSamples.length; i++) {
            const s = trailSamples[i];
            const age = tSec - s.t;
            if (age < 0 || age > trailDecay) continue;
            const dx = cx - s.x;
            const dy = cy - s.y;
            const distSq = dx * dx + dy * dy;
            if (distSq < trailRadiusSq) {
              const ageFactor = 1.0 - age / trailDecay;
              const radial = 1.0 - Math.sqrt(distSq) / trailRadius;
              const boost = radial * radial * ageFactor * 0.26;
              alpha += boost;
              hoverMix = Math.max(hoverMix, boost * 2.5);
            }
          }

          for (let i = 0; i < shockwaves.length; i++) {
            const w = shockwaves[i];
            const age = tSec - w.t;
            if (age < 0 || age > shockDuration) continue;
            const dx = cx - w.x;
            const dy = cy - w.y;
            const dist = Math.sqrt(dx * dx + dy * dy);
            const frontRadius = age * shockSpeed;
            const delta = Math.abs(dist - frontRadius);
            if (delta < bandWidth) {
              const ringFalloff = 1.0 - delta / bandWidth;
              const ageDecay = Math.max(0.0, 1.0 - age / shockDuration);
              const boost = ringFalloff * ringFalloff * ageDecay * 0.62;
              alpha += boost;
              shockBoost = Math.max(shockBoost, ringFalloff * ageDecay);
            }
          }

          let targetFont = baseFont;
          if (shockBoost > 0.42) {
            targetFont = shockFontPeak;
          } else if (shockBoost > 0.16) {
            targetFont = shockFontMid;
          }
          if (targetFont !== currentFont) {
            ctx.font = targetFont;
            currentFont = targetFont;
          }

          const clampedAlpha = Math.min(shockBoost > 0.12 ? 0.88 : 0.58, alpha);
          if (shockBoost > 0.16) {
            ctx.fillStyle = (document.documentElement.getAttribute("data-theme") === "light" ? "rgba(5, 150, 105, " : "rgba(52, 211, 153, ") + clampedAlpha.toFixed(3) + ")";
          } else if (hoverMix > 0.18) {
            ctx.fillStyle = (document.documentElement.getAttribute("data-theme") === "light" ? "rgba(2, 132, 199, " : "rgba(34, 211, 238, ") + clampedAlpha.toFixed(3) + ")";
          } else {
            ctx.fillStyle = (document.documentElement.getAttribute("data-theme") === "light" ? "rgba(100, 116, 139, " : "rgba(147, 166, 189, ") + clampedAlpha.toFixed(3) + ")";
          }
          ctx.fillText(".", cx, cy);
        }
      }

      for (let i = 0; i < shockwaves.length; i++) {
        const w = shockwaves[i];
        const age = tSec - w.t;
        if (age < 0 || age > shockDuration) continue;
        const radius = age * shockSpeed;
        const fade = Math.max(0.0, 1.0 - age / shockDuration);
        ctx.beginPath();
        ctx.arc(w.x, w.y, radius, 0, Math.PI * 2);
        ctx.strokeStyle = "rgba(52, 211, 153, " + (fade * fade * 0.24).toFixed(3) + ")";
        ctx.lineWidth = 1.5;
        ctx.stroke();
      }
    }

    let rafId = null;

    function tick() {
      rafId = null;
      if (document.hidden) return;
      drawFrame(nowSec());
      rafId = requestAnimationFrame(tick);
    }

    function startLoop() {
      if (reducedMotion || document.hidden || rafId !== null) return;
      rafId = requestAnimationFrame(tick);
    }

    function stopLoop() {
      if (rafId !== null) {
        cancelAnimationFrame(rafId);
        rafId = null;
      }
    }

    resize();
    if (!reducedMotion) {
      startLoop();
      document.addEventListener("visibilitychange", () => {
        if (document.hidden) {
          stopLoop();
        } else {
          startLoop();
        }
      });
    }
  })();

  // 2. Close mobile drawer when a nav link is tapped
  const drawerCheckbox = document.getElementById("mobile-nav-drawer");
  if (drawerCheckbox) {
    document.querySelectorAll(".drawer-link").forEach((link) => {
      link.addEventListener("click", () => {
        drawerCheckbox.checked = false;
      });
    });
  }

  // 3. Screenshot tabs (with ARIA keyboard navigation) and daisyUI dialog lightbox
  const tabs = Array.from(document.querySelectorAll(".tab-btn"));
  const showcasePanel = document.getElementById("showcase-panel");
  const stageImg = document.getElementById("showcase-img");
  const captionEl = document.getElementById("showcase-caption");
  const stage = document.getElementById("showcase-stage");
  const lightbox = document.getElementById("lightbox");
  const lightboxImg = document.getElementById("lightbox-img");
  const lightboxCaption = document.getElementById("lightbox-caption");

  const siteThemeButtons = Array.from(document.querySelectorAll(".theme-btn"));
  const modeButtons = Array.from(document.querySelectorAll(".mode-btn"));
  const initialTheme = document.documentElement.getAttribute("data-theme") === "light" ? "light" : "dark";
  let currentMode = initialTheme;

  function syncModeButtons(mode) {
    modeButtons.forEach((b) => {
      const active = b.dataset.mode === mode;
      b.classList.toggle("active", active);
      b.setAttribute("aria-pressed", active ? "true" : "false");
    });
  }

  function syncThemeButtons(theme) {
    siteThemeButtons.forEach((b) => {
      const active = b.dataset.themeChoice === theme;
      b.classList.toggle("active", active);
      b.setAttribute("aria-pressed", active ? "true" : "false");
    });
  }

  function updateShowcaseImage(btn) {
    if (!btn) return;
    const base = btn.dataset.base;
    stageImg.src = base ? `img/${base}-${currentMode}.png` : btn.dataset.src;
    stageImg.alt = `${btn.dataset.alt} (${currentMode} mode)`;
    captionEl.textContent = btn.dataset.caption;
  }

  function applyScreenshotMode(mode) {
    currentMode = mode === "light" ? "light" : "dark";
    syncModeButtons(currentMode);
    const activeTab = tabs.find((t) => t.classList.contains("active")) || tabs[0];
    updateShowcaseImage(activeTab);
  }

  function applySiteTheme(theme, persist) {
    const next = theme === "light" ? "light" : "dark";
    document.documentElement.setAttribute("data-theme", next);
    syncThemeButtons(next);
    if (persist) {
      try {
        localStorage.setItem("shermanst-site-theme", next);
      } catch (e) {}
    }
    applyScreenshotMode(next);
  }

  function selectTab(btn, moveFocus) {
    tabs.forEach((t) => {
      const isSelected = t === btn;
      t.classList.toggle("active", isSelected);
      t.setAttribute("aria-selected", isSelected ? "true" : "false");
      t.setAttribute("tabindex", isSelected ? "0" : "-1");
    });
    if (showcasePanel && btn.id) {
      showcasePanel.setAttribute("aria-labelledby", btn.id);
    }
    updateShowcaseImage(btn);
    if (moveFocus) {
      btn.focus();
    }
  }

  // Sync initial UI state with active theme on load
  syncThemeButtons(initialTheme);
  applyScreenshotMode(initialTheme);

  siteThemeButtons.forEach((tBtn) => {
    tBtn.addEventListener("click", () => {
      applySiteTheme(tBtn.dataset.themeChoice, true);
    });
  });

  modeButtons.forEach((mBtn) => {
    mBtn.addEventListener("click", () => {
      applyScreenshotMode(mBtn.dataset.mode);
    });
  });

  if (window.matchMedia) {
    const mq = window.matchMedia("(prefers-color-scheme: light)");
    const onSystemChange = (e) => {
      try {
        const saved = localStorage.getItem("shermanst-site-theme");
        if (saved === "light" || saved === "dark") return;
      } catch (err) {}
      applySiteTheme(e.matches ? "light" : "dark", false);
    };
    if (mq.addEventListener) {
      mq.addEventListener("change", onSystemChange);
    }
  }

  tabs.forEach((btn, idx) => {
    btn.addEventListener("click", () => selectTab(btn, false));
    btn.addEventListener("keydown", (event) => {
      let nextIdx = null;
      if (event.key === "ArrowRight") {
        nextIdx = (idx + 1) % tabs.length;
      } else if (event.key === "ArrowLeft") {
        nextIdx = (idx - 1 + tabs.length) % tabs.length;
      } else if (event.key === "Home") {
        nextIdx = 0;
      } else if (event.key === "End") {
        nextIdx = tabs.length - 1;
      }
      if (nextIdx !== null) {
        event.preventDefault();
        selectTab(tabs[nextIdx], true);
      }
    });
  });

  if (stage && lightbox && typeof lightbox.showModal === "function") {
    stage.addEventListener("click", () => {
      lightboxImg.src = stageImg.src;
      lightboxImg.alt = stageImg.alt;
      lightboxCaption.textContent = captionEl.textContent;
      lightbox.showModal();
    });
    lightbox.addEventListener("click", (event) => {
      if (event.target === lightbox) {
        lightbox.close();
      }
    });
  }

  // 4. Copy buttons
  document.querySelectorAll(".copy-btn").forEach((btn) => {
    btn.addEventListener("click", async () => {
      const target = document.getElementById(btn.dataset.copy);
      if (!target) return;
      try {
        await navigator.clipboard.writeText(target.textContent.trim());
        const prev = btn.textContent;
        btn.textContent = "Copied";
        setTimeout(() => {
          btn.textContent = prev;
        }, 1500);
      } catch (_) {
        btn.textContent = "Select text";
      }
    });
  });
})();
