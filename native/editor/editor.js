// The message editor inside WKWebView (see ZestMail/Compose/EditorView.swift). Runs in a separate script world:
// JavaScript is off for the page itself and for the quote.
import { Editor } from '@tiptap/core'
import Image from '@tiptap/extension-image'
import { Placeholder } from '@tiptap/extensions'
import StarterKit from '@tiptap/starter-kit'

const maxImage = 5 * 1024 * 1024
const post = message => window.webkit.messageHandlers.editor.postMessage(message)

let editor
let edited = false
let timer

function reportState() {
  const active = name => editor.isActive(name)
  post({
    type: 'state', bold: active('bold'), italic: active('italic'), underline: active('underline'),
    bulletList: active('bulletList'), orderedList: active('orderedList'), blockquote: active('blockquote'),
    link: editor.getAttributes('link').href ?? ''
  })
}

function insertImages(files) {
  const images = [...files].filter(file => file.type.startsWith('image/'))
  for (const file of images) {
    if (file.size > maxImage) {
      post({ type: 'problem', text: 'This image is too large to paste. Attach it as a file instead.' })
      continue
    }
    const reader = new FileReader()
    reader.onload = () => editor.chain().focus().setImage({ src: reader.result }).run()
    reader.readAsDataURL(file)
  }
  return images.length > 0
}

function showQuote(html) {
  const area = document.getElementById('quote')
  if (!html) return
  const button = (text, title, action) => {
    const element = document.createElement('button')
    element.textContent = text
    element.title = title
    element.setAttribute('aria-label', title)
    element.addEventListener('click', action)
    return element
  }
  const content = document.createElement('div')
  content.className = 'quoted'
  content.hidden = true
  content.innerHTML = html // already sanitized on the Swift side
  const toggle = button('•••', 'Show quoted text', () => {
    content.hidden = !content.hidden
    remove.hidden = content.hidden
    toggle.title = content.hidden ? 'Show quoted text' : 'Hide quoted text'
    toggle.setAttribute('aria-label', toggle.title)
  })
  const remove = button('Remove', 'Remove quoted text', () => {
    area.replaceChildren()
    post({ type: 'quoteRemoved' })
  })
  remove.hidden = true
  area.replaceChildren(toggle, remove, content)
}

window.zest = {
  init(html, quote) {
    editor = new Editor({
      element: document.getElementById('editor'),
      extensions: [
        StarterKit.configure({ link: { openOnClick: false, defaultProtocol: 'https' } }),
        Image.configure({ allowBase64: true, inline: true }),
        Placeholder.configure({ placeholder: 'Write your message…' })
      ],
      content: html,
      editorProps: {
        attributes: { 'aria-label': 'Message', spellcheck: 'true' },
        handlePaste: (_, event) => !event.clipboardData?.getData('text/html') && insertImages(event.clipboardData?.files ?? [])
      },
      onUpdate() {
        edited = true
        clearTimeout(timer)
        timer = setTimeout(() => post({ type: 'change', html: editor.getHTML() }), 250)
      },
      onTransaction: reportState
    })
    // A click on the empty space below the text places the cursor at the end.
    document.getElementById('editor').addEventListener('mousedown', (event) => {
      if (event.target.id === 'editor') { event.preventDefault(); editor.commands.focus('end') }
    })
    // StarterKit adds an empty paragraph after a list or a quote at the end, but only on the first transaction, which
    // would be the user placing the cursor. Let it happen now: that is not an edit.
    editor.view.dispatch(editor.state.tr)
    edited = false
    clearTimeout(timer)
    showQuote(quote)
    return true
  },
  /** The current text; null means the user changed nothing and there is nothing to save again. */
  html() {
    clearTimeout(timer)
    return edited ? editor.getHTML() : null
  },
  focus() { editor?.commands.focus('start') },
  insert(html) { editor.commands.insertContent(html) },
  run(command) { editor.chain().focus()[command]().run() },
  link(url) {
    const chain = editor.chain().focus().extendMarkRange('link')
    if (!url) return chain.unsetLink().run()
    const href = /^[a-z][a-z0-9+.-]*:/i.test(url) ? url : url.includes('@') && !url.includes('/') ? `mailto:${url}` : `https://${url}`
    if (editor.state.selection.empty && !editor.isActive('link')) {
      return chain.insertContent({ type: 'text', text: url, marks: [{ type: 'link', attrs: { href } }] }).run()
    }
    return chain.setLink({ href }).run()
  }
}
