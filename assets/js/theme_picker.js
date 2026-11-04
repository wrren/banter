// Theme picker. Expects option elements carrying `data-theme-option` and
// the cookie name in `data-cookie` (BanterWeb.Theme.cookie/0). Applies the
// choice to <html data-theme> immediately and stores it in the cookie so
// the server renders it on the next page load. The element must be
// `phx-update="ignore"` since the hook manages the selection state.

const ONE_YEAR = 60 * 60 * 24 * 365

export const ThemePicker = {
  mounted() {
    this.mark(document.documentElement.dataset.theme)

    this.el.addEventListener("click", event => {
      const option = event.target.closest("[data-theme-option]")
      if (!option) return

      const theme = option.dataset.themeOption
      const secure = location.protocol === "https:" ? "; secure" : ""

      document.documentElement.dataset.theme = theme
      document.cookie =
        `${this.el.dataset.cookie}=${encodeURIComponent(theme)}; path=/; max-age=${ONE_YEAR}; samesite=lax${secure}`
      this.mark(theme)
    })
  },

  mark(theme) {
    this.el.querySelectorAll("[data-theme-option]").forEach(option => {
      option.setAttribute("aria-pressed", String(option.dataset.themeOption === theme))
    })
  },
}
