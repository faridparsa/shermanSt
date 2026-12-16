(function () {
  const tabs = Array.from(document.querySelectorAll(".tab-btn"));
  const stageImg = document.getElementById("showcase-img");
  const captionEl = document.getElementById("showcase-caption");
  const stage = document.getElementById("showcase-stage");
  const lightbox = document.getElementById("lightbox");
  const lightboxImg = document.getElementById("lightbox-img");
  const lightboxCaption = document.getElementById("lightbox-caption");
  const lightboxClose = document.getElementById("lightbox-close");

  function selectTab(btn) {
    tabs.forEach((t) => {
      const isSelected = t === btn;
      t.classList.toggle("active", isSelected);
      t.setAttribute("aria-selected", isSelected ? "true" : "false");
    });
    stageImg.src = btn.dataset.src;
    stageImg.alt = btn.dataset.alt;
    captionEl.textContent = btn.dataset.caption;
  }

  tabs.forEach((btn) => {
    btn.addEventListener("click", () => selectTab(btn));
  });

  if (stage) {
    stage.addEventListener("click", () => {
      lightboxImg.src = stageImg.src;
      lightboxImg.alt = stageImg.alt;
      lightboxCaption.textContent = captionEl.textContent;
      lightbox.classList.add("open");
      lightbox.setAttribute("aria-hidden", "false");
    });
  }

  function closeLightbox() {
    lightbox.classList.remove("open");
    lightbox.setAttribute("aria-hidden", "true");
  }

  if (lightboxClose) {
    lightboxClose.addEventListener("click", closeLightbox);
  }

  if (lightbox) {
    lightbox.addEventListener("click", (event) => {
      if (event.target === lightbox) {
        closeLightbox();
      }
    });
  }

  document.addEventListener("keydown", (event) => {
    if (event.key === "Escape" && lightbox.classList.contains("open")) {
      closeLightbox();
    }
  });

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
