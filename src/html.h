// Facet HTML parser: single-pass tokenizer + tree builder that can suspend on <script>.
#pragma once
#include "dom.h"
namespace facet {
class HtmlParser {
 public:
  HtmlParser(Document* doc, Str input);
  // Parses until the end or until a </script> closes. Returns the script to run, or null when finished.
  Element* run();
  bool done() const { return done_; }
  ~HtmlParser() { while (!stack_.empty()) { Node* n = stack_.back(); stack_.pop_back(); if (n != (Node*)doc_) n->deref(); } }
  void write(sv s) { in_.insert(pos_, s); }  // document.write
  // Parses `html` as the children of `context` (innerHTML); returns a fragment with refs == 0.
  static Node* parseFragment(Document* doc, sv html, Element* context);

 private:
  Document* doc_;
  Str in_;
  size_t pos_ = 0;
  std::vector<Node*> stack_;
  bool fragment_ = false, done_ = false;
  Str text_;
  Element* pendingScript_ = nullptr;

  Node* top() { return stack_.back(); }
  void push(Node* n) { if (n != (Node*)doc_) n->ref(); stack_.push_back(n); }  // a script may remove what is still open
  Node* insertionParent();
  void flushText();
  void ensureBody(Atom incoming);
  void startTag(sv name, std::vector<Attr>& attrs, bool selfClose);
  void endTag(sv name);
  void popTo(size_t idx);
  void pop();
  bool inScope(Atom t, bool button = false);
  void closeP();
  void rawText(Element* e, bool decode);
};
Str decodeEntities(sv s);
}  // namespace facet
