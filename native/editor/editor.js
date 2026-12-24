// The message editor inside WKWebView (see ZestMail/Compose/EditorView.swift). Runs in a separate script world:
// JavaScript is off for the page itself and for the quote.
import { Editor, Node } from '@tiptap/core'
import Image from '@tiptap/extension-image'
import { Placeholder } from '@tiptap/extensions'
import { DOMParser as ModelParser } from '@tiptap/pm/model'
import StarterKit from '@tiptap/starter-kit'

const maxImage = 5 * 1024 * 1024
const post = message => window.webkit.messageHandlers.editor.postMessage(message)

let editor
let edited = false
let timer
/** The editor holds one signature (the settings), not a message. */
let isSignature = false

// The signature of a message is a block of its own, so that another one can take its place. One made of plain text is
// edited like the rest of the message. One with a layout of its own (tables, styles) would lose it in the editor, so it
// is kept as it is: a single thing that can be deleted or replaced, but not edited.

const signatureClass = 'zest-signature'
const plainTags = new Set(['P', 'DIV', 'BR', 'B', 'STRONG', 'I', 'EM', 'U', 'S', 'A', 'UL', 'OL', 'LI', 'BLOCKQUOTE', 'IMG'])
const plainAttributes = new Set(['href', 'src', 'alt', 'title', 'target', 'rel'])

const isPlain = root => [...root.querySelectorAll('*')].every(element => plainTags.has(element.tagName) &&
  [...element.attributes].every(({ name, value }) => plainAttributes.has(name) || (name === 'dir' && value === 'ltr')))

/** Outside the page: nothing in it is loaded. */
const parse = html => {
  const { body } = document.implementation.createHTMLDocument('')
  body.innerHTML = html
  return body
}

const Signature = Node.create({
  name: 'signature',
  group: 'block',
  content: 'block+',
  isolating: true,
  defining: true,
  parseHTML: () => [{ tag: `div.${signatureClass}`, priority: 60, getAttrs: element => isPlain(element) && null }],
  renderHTML: () => ['div', { class: signatureClass }, 0]
})

const LaidOutSignature = Node.create({
  name: 'laidOutSignature',
  group: 'block',
  atom: true,
  isolating: true,
  addAttributes: () => ({ html: { default: '', parseHTML: element => element.innerHTML, rendered: false } }),
  parseHTML: () => [{ tag: `div.${signatureClass}`, priority: 60, getAttrs: element => !isPlain(element) && null }],
  renderHTML({ node }) {
    const element = parse('').ownerDocument.createElement('div')
    element.className = signatureClass
    element.innerHTML = node.attrs.html // already sanitized on the Swift side
    return element
  }
})

const isSignatureNode = node => node.type.name === 'signature' || node.type.name === 'laidOutSignature'

function findSignature(doc) {
  let found
  doc.forEach((node, offset) => { if (!found && isSignatureNode(node)) found = { node, from: offset, to: offset + node.nodeSize } })
  return found
}

/** What is in the editor. The settings get a signature without its block. */
function contentHTML() {
  if (!isSignature) return editor.getHTML()
  const body = parse(editor.getHTML())
  body.querySelectorAll(`div.${signatureClass}`).forEach(element => element.replaceWith(...element.childNodes))
  while (body.lastElementChild?.tagName === 'P' && !body.lastElementChild.childNodes.length) body.lastElementChild.remove()
  return body.innerHTML
}

function reportState() {
  const active = name => editor.isActive(name)
  post({
    type: 'state', bold: active('bold'), italic: active('italic'), underline: active('underline'),
    bulletList: active('bulletList'), orderedList: active('orderedList'), blockquote: active('blockquote'),
    link: editor.getAttributes('link').href ?? '',
    hasLayout: findSignature(editor.state.doc)?.node.type.name === 'laidOutSignature'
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
  init(html, quote, mode) {
    isSignature = mode === 'signature'
    // Text that can be edited needs no block around it here.
    if (isSignature && html && !isPlain(parse(html))) html = `<div class="${signatureClass}">${html}</div>`
    editor = new Editor({
      element: document.getElementById('editor'),
      extensions: [
        StarterKit.configure({ link: { openOnClick: false, defaultProtocol: 'https' } }),
        Image.configure({ allowBase64: true, inline: true }),
        Signature,
        LaidOutSignature,
        Placeholder.configure({ placeholder: isSignature ? 'Write a signature…' : 'Write your message…' })
      ],
      content: html,
      editorProps: {
        attributes: { 'aria-label': isSignature ? 'Signature' : 'Message', spellcheck: 'true' },
        // A signature copied from another message is ordinary text here.
        transformPastedHTML: html => {
          const body = parse(html)
          body.querySelectorAll(`.${signatureClass}`).forEach(element => element.classList.remove(signatureClass))
          return body.innerHTML
        },
        handlePaste: (_, event) => !event.clipboardData?.getData('text/html') && insertImages(event.clipboardData?.files ?? [])
      },
      onUpdate() {
        edited = true
        clearTimeout(timer)
        timer = setTimeout(() => post({ type: 'change', html: contentHTML() }), 250)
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
    return edited ? contentHTML() : null
  },
  focus() { editor?.commands.focus('start') },
  /** Puts a signature in the place of the one that is there, or at the end. An empty one only removes it. */
  setSignature(html) {
    const { doc, schema, tr } = editor.state
    const old = findSignature(doc)
    const block = html ? parse(`<div class="${signatureClass}">${html}</div>`) : null
    let node
    if (block) ModelParser.fromSchema(schema).parse(block).forEach(child => { if (!node && isSignatureNode(child)) node = child })
    if (old && node) {
      tr.replaceWith(old.from, old.to, node)
    } else if (old) {
      // Together with the empty line that is kept after it, unless nothing else is left.
      const next = doc.nodeAt(old.to)
      const isLast = next && !next.content.size && old.to + next.nodeSize === doc.content.size && old.from > 0
      tr.delete(old.from, isLast ? doc.content.size : old.to)
    } else if (node) {
      const last = doc.lastChild
      const isApart = last.type.name === 'paragraph' && !last.content.size
      tr.insert(doc.content.size, isApart ? node : [schema.nodes.paragraph.create(), node])
    }
    if (tr.docChanged) editor.view.dispatch(tr)
  },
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
