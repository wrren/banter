// Conversation font size, remembered per browser in localStorage and
// applied through the `--chat-font-size` CSS variable (see `.chat-text`
// in app.css).

const STORAGE_KEY = "banter:chat-font-size"
const DEFAULT_SIZE = 13
const MIN_SIZE = 10
const MAX_SIZE = 24

const clamp = size => Math.min(MAX_SIZE, Math.max(MIN_SIZE, size))

function storedSize() {
  try {
    const size = parseInt(localStorage.getItem(STORAGE_KEY), 10)
    return Number.isFinite(size) ? clamp(size) : DEFAULT_SIZE
  } catch (_error) {
    // storage unavailable (e.g. disabled by privacy settings)
    return DEFAULT_SIZE
  }
}

function storeSize(size) {
  try {
    if (size === DEFAULT_SIZE) {
      localStorage.removeItem(STORAGE_KEY)
    } else {
      localStorage.setItem(STORAGE_KEY, String(size))
    }
  } catch (_error) {
    // storage unavailable: the size still applies for this page
  }
}

function applySize(size) {
  document.documentElement.style.setProperty("--chat-font-size", `${size}px`)
}

// Call before the LiveSocket connects so the saved size is in place on
// first render instead of jumping once the hook mounts.
export function restoreChatFontSize() {
  applySize(storedSize())
}

// Expects buttons carrying `data-font-step` ("-1", "1" or "reset") and an
// element marked `data-font-size-label`. The element must be
// `phx-update="ignore"` since the hook manages the label and disabled states.
export const ChatFontSize = {
  mounted() {
    this.render(storedSize())

    this.el.addEventListener("click", event => {
      const button = event.target.closest("[data-font-step]")
      if (!button) return

      const step = button.dataset.fontStep
      const size = step === "reset" ? DEFAULT_SIZE : clamp(storedSize() + Number(step))

      storeSize(size)
      applySize(size)
      this.render(size)
    })
  },

  render(size) {
    this.el.querySelector("[data-font-size-label]").textContent = `${size}px`
    this.el.querySelector('[data-font-step="-1"]').disabled = size <= MIN_SIZE
    this.el.querySelector('[data-font-step="1"]').disabled = size >= MAX_SIZE
  },
}
