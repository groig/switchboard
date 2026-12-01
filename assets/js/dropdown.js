// Keep the menu in the top layer so scrollable tables cannot clip it.
export default {
  mounted() {
    this.trigger = this.el.querySelector("[popovertarget]")
    this.menu = this.el.querySelector("[popover]")
    this.events = new AbortController()
    const options = {signal: this.events.signal}

    this.menu.addEventListener("toggle", () => this.onToggle(), options)
    this.el.addEventListener("keydown", event => this.onKeyDown(event), options)
    this.el.addEventListener("switchboard:dropdown-close", () => this.close(true), options)
  },

  updated() {
    this.position()
  },

  destroyed() {
    this.events.abort()
    this.positionEvents?.abort()
  },

  isOpen() {
    return this.menu.matches(":popover-open")
  },

  close(restoreFocus = false) {
    if (!this.isOpen()) return
    this.menu.hidePopover()
    if (restoreFocus) this.trigger.focus({preventScroll: true})
  },

  onToggle() {
    const open = this.isOpen()
    this.trigger.setAttribute("aria-expanded", String(open))
    this.positionEvents?.abort()
    if (!open) return

    this.position()
    if (!this.menu.contains(document.activeElement)) this.items()[0]?.focus()

    this.positionEvents = new AbortController()
    const options = {signal: this.positionEvents.signal}
    window.addEventListener("resize", () => this.position(), options)
    window.addEventListener("scroll", event => {
      if (event.target !== this.menu) this.position()
    }, {...options, capture: true})
  },

  position() {
    if (!this.isOpen()) return
    const {left, right, top, bottom} = this.trigger.getBoundingClientRect()
    const {clientWidth, clientHeight} = document.documentElement
    if (bottom <= 0 || top >= clientHeight || right <= 0 || left >= clientWidth) {
      this.close()
      return
    }

    const gap = 4
    const gutter = 8
    const {menu} = this
    const naturalHeight = menu.scrollHeight + menu.offsetHeight - menu.clientHeight
    const above = top - gap - gutter
    const below = clientHeight - bottom - gap - gutter
    const flip = naturalHeight > below && above > below

    menu.style.maxHeight = `${Math.max(0, flip ? above : below)}px`
    const {width, height} = menu.getBoundingClientRect()
    const x = this.el.dataset.align === "end" ? right - width : left
    menu.style.left = `${Math.max(gutter, Math.min(x, clientWidth - width - gutter))}px`
    menu.style.top = `${flip ? top - height - gap : bottom + gap}px`
  },

  items() {
    return Array.from(this.menu.querySelectorAll("[role=menuitem]:not(:disabled)"))
  },

  onKeyDown(event) {
    const items = this.items()
    const last = items.length - 1

    if (event.target === this.trigger && ["ArrowDown", "ArrowUp"].includes(event.key)) {
      event.preventDefault()
      if (!this.isOpen()) this.trigger.click()
      this.position()
      items[event.key === "ArrowUp" ? last : 0]?.focus()
      return
    }

    if (!this.isOpen()) return

    if (event.key === "Escape") {
      event.preventDefault()
      event.stopPropagation()
      this.close(true)
      return
    }

    if (event.key === "Tab") {
      this.close(true)
      return
    }

    const index = items.indexOf(event.target)
    if (index < 0) return
    const positions = {ArrowDown: (index + 1) % items.length, ArrowUp: (index + last) % items.length, Home: 0, End: last}
    if (!Object.hasOwn(positions, event.key)) return
    event.preventDefault()
    items[positions[event.key]].focus()
  }
}
