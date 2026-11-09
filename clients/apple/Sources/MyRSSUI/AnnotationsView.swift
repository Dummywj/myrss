import MyRSSKit
import SwiftUI

struct AnnotationDraft: Identifiable {
    let id = UUID()
    var existing: Annotation?
    var anchor: AnnotationAnchor
    var style: AnnotationStyle = .highlight
    var note = ""
}

struct AnnotationEditor: View {
    let model: AnnotationsModel
    let articleID: String
    @Binding var draft: AnnotationDraft?
    @State private var style: AnnotationStyle
    @State private var note: String
    @State private var saving = false
    @Environment(\.dismiss) private var dismiss
    init(model: AnnotationsModel, articleID: String, draft: Binding<AnnotationDraft?>, value: AnnotationDraft) {
        self.model = model; self.articleID = articleID; _draft = draft
        _style = State(initialValue: value.style); _note = State(initialValue: value.note)
    }
    var body: some View {
        NavigationStack {
            Form {
                if let draft { Text(draft.anchor.quote).textSelection(.enabled) }
                Picker("样式", selection: $style) {
                    Text("黄色高亮").tag(AnnotationStyle.highlight)
                    Text("红色下划线").tag(AnnotationStyle.underline)
                }
                TextEditor(text: $note).frame(minHeight: 130).accessibilityLabel("注释内容")
                Text("\(note.unicodeScalars.count)/2000").foregroundStyle(.secondary)
                if let message = model.message { Text(message).foregroundStyle(.red) }
                if let existing = draft?.existing {
                    Button("删除注释", role: .destructive) {
                        saving = true
                        Task { if await model.delete(existing) { draft = nil; dismiss() }; saving = false }
                    }.disabled(saving)
                }
            }
            .navigationTitle("注释")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { draft = nil; dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        guard let value = draft else { return }
                        saving = true
                        Task {
                            if await model.save(articleID: articleID, id: value.existing?.id, style: style,
                                                note: note.isEmpty ? nil : note, anchor: value.anchor) { draft = nil; dismiss() }
                            saving = false
                        }
                    }.disabled(saving || note.unicodeScalars.count > 2000)
                }
            }
            .onChange(of: note) { _, value in draft?.note = value }
            .onChange(of: style) { _, value in draft?.style = value }
        }
        .interactiveDismissDisabled(saving || !note.isEmpty)
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 360)
        #endif
    }
}

struct AnnotationsPanel: View {
    let model: AnnotationsModel
    var articleID: String?
    var onOpen: (Annotation) -> Void
    @State private var thisArticle: Bool
    @State private var editDraft: AnnotationDraft?
    @State private var editArticleID = ""
    @State private var showEditor = false
    init(model: AnnotationsModel, articleID: String? = nil, onOpen: @escaping (Annotation) -> Void) {
        self.model = model; self.articleID = articleID; self.onOpen = onOpen
        _thisArticle = State(initialValue: articleID != nil)
    }
    var body: some View {
        VStack {
            if articleID != nil { Toggle("仅此文章", isOn: $thisArticle).padding() }
            List {
                ForEach(model.items) { item in
                    Button { onOpen(item) } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(item.anchor.quote).lineLimit(3)
                                .foregroundStyle(item.style == .underline ? Color.red : Color.primary)
                                .padding(3).background(item.style == .highlight ? Color.yellow.opacity(0.3) : Color.clear)
                            if let note = item.note, !note.isEmpty { Text(note).foregroundStyle(.primary) }
                            Text(item.articleTitle).font(.caption).foregroundStyle(.secondary)
                            Text(item.createdAt, style: .date).font(.caption).foregroundStyle(.secondary)
                            if item.orphaned { Text("原文已变化，无法定位").font(.caption).foregroundStyle(.secondary) }
                        }
                    }.buttonStyle(.plain)
                    .contextMenu {
                        Button("编辑注释") {
                            editArticleID = item.articleID
                            editDraft = AnnotationDraft(existing: item, anchor: item.anchor, style: item.style, note: item.note ?? "")
                            showEditor = true
                        }
                    }
                }
                if model.items.isEmpty, !model.isLoading, model.message == nil { Text("暂无注释").foregroundStyle(.secondary) }
                if let message = model.message {
                    Text(message).foregroundStyle(.red)
                    Button("重试") { Task { await model.load(articleID: thisArticle ? articleID : nil) } }
                }
                if model.nextCursor != nil { Button("加载更多") { Task { await model.loadMore() } } }
                if model.isLoading { ProgressView() }
            }
        }
        .navigationTitle("注释")
        .sheet(isPresented: $showEditor) {
            if let value = editDraft { AnnotationEditor(model: model, articleID: editArticleID, draft: $editDraft, value: value) }
        }
        .task(id: thisArticle) { await model.load(articleID: thisArticle ? articleID : nil) }
    }
}

struct NotesBrowser: View {
    let articles: ArticlesModel
    let library: LibraryModel
    @State private var notes: AnnotationsModel
    @State private var selected: Annotation?
    var articleID: String?
    @Environment(\.dismiss) private var dismiss
    init(articles: ArticlesModel, library: LibraryModel, articleID: String? = nil) {
        self.articleID = articleID
        self.articles = articles; self.library = library
        _notes = State(initialValue: AnnotationsModel(client: articles.client))
    }
    var body: some View {
        NavigationStack {
            AnnotationsPanel(model: notes, articleID: articleID) { selected = $0 }
                .navigationDestination(item: $selected) { annotation in
                    ArticleReaderView(id: annotation.articleID, articles: articles, library: library, targetAnnotation: annotation)
                }
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } } }
        }
        #if os(macOS)
        .frame(minWidth: 760, minHeight: 600)
        #endif
    }
}
