package yggdrasil

// TF-IDF "vector" index (Yggdrasil analog of Locode's vector_index without
// a neural embedding dependency): builds a term-frequency index over the
// workspace on each query, scores lines by tf-idf with a document-level
// bonus, and returns ranked passages. Deterministic, offline, no model
// downloads — a strict upgrade over plain keyword counting.

import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"

@(private = "file")
tfidf_skip_dirs := []string{".git", "node_modules", "target", "llama", "dist", "build", ".venv", "__pycache__", ".yggdrasil"}

@(private = "file")
tfidf_tokenize :: proc(text: string) -> []string {
	lower := strings.to_lower(text, context.temp_allocator)
	terms := make([dynamic]string)
	start := -1
	for i := 0; i <= len(lower); i += 1 {
		c := i < len(lower) ? lower[i] : byte(' ')
		if (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' {
			if start < 0 {
				start = i
			}
		} else if start >= 0 {
			if term := lower[start:i]; len(term) >= 2 {
				append(&terms, term)
			}
			start = -1
		}
	}
	return terms[:]
}

@(private = "file")
Tf_Idf_Doc :: struct {
	rel:   string,
	lines: []string,
	tf:    map[string]int, // term -> total count in doc
}

@(private = "file")
tfidf_walk :: proc(dir: string, rel: string, prefix: string, docs: ^[dynamic]Tf_Idf_Doc, depth: int) {
	if depth > 6 || len(docs^) >= 600 {
		return
	}
	f, err := os.open(dir, {.Read})
	if err != nil {
		return
	}
	entries, derr := os.read_directory(f, 0, context.allocator)
	os.close(f)
	if derr != nil {
		return
	}
	for e in entries {
		if len(docs^) >= 600 {
			return
		}
		if e.type == .Directory {
			skip := false
			for s in tfidf_skip_dirs {
				if e.name == s {
					skip = true
					break
				}
			}
			if !skip {
				child_rel := len(rel) == 0 ? e.name : strings.concatenate({rel, "/", e.name})
				tfidf_walk(strings.concatenate({dir, "/", e.name}), child_rel, prefix, docs, depth + 1)
			}
		} else if e.type == .Regular {
			disp := len(rel) == 0 ? e.name : strings.concatenate({rel, "/", e.name}, context.temp_allocator)
			if len(prefix) > 0 && !strings.has_prefix(disp, prefix) {
				continue
			}
			data, ferr := os.read_entire_file(strings.concatenate({dir, "/", e.name}), context.temp_allocator)
			if ferr != nil || len(data) == 0 || len(data) > 400_000 || is_probably_binary(data) {
				continue
			}
			doc := Tf_Idf_Doc{rel = disp, tf = make(map[string]int)}
			doc.lines = rust_lines(string(data))
			for t in tfidf_tokenize(string(data)) {
				doc.tf[t] = doc.tf[t] + 1
			}
			if len(doc.tf) > 0 {
				append(docs, doc)
			}
		}
	}
}

Tf_Idf_Hit :: struct {
	path:  string,
	line:  int,
	score: f64,
	text:  string,
}

// Core TF-IDF search used by the semantic_search tool.
semantic_search_tfidf :: proc(workspace: string, query: string, prefix: string, limit: int) -> []Tf_Idf_Hit {
	terms := tfidf_tokenize(query)
	if len(terms) == 0 {
		return nil
	}
	docs := make([dynamic]Tf_Idf_Doc)
	tfidf_walk(workspace, "", prefix, &docs, 0)
	if len(docs) == 0 {
		return nil
	}
	// Document frequency per query term.
	df := make(map[string]int)
	for d in docs {
		seen := make(map[string]bool, context.temp_allocator)
		for t in terms {
			if _, ok := d.tf[t]; ok && !seen[t] {
				seen[t] = true
				df[t] = df[t] + 1
			}
		}
	}
	n := f64(len(docs))
	idf := make(map[string]f64)
	for t in terms {
		idf[t] = math.ln((n + 1) / (f64(df[t]) + 0.5))
	}
	hits := make([dynamic]Tf_Idf_Hit)
	for d in docs {
		doc_bonus := 0.0
		for t in terms {
			if c, ok := d.tf[t]; ok {
				doc_bonus += (1 + math.ln(f64(c))) * idf[t]
			}
		}
		if doc_bonus <= 0 {
			continue
		}
		for line, li in d.lines {
			lt := tfidf_tokenize(line)
			if len(lt) == 0 {
				continue
			}
			lc := make(map[string]int, context.temp_allocator)
			for t in lt {
				lc[t] = lc[t] + 1
			}
			score := doc_bonus * 0.05
			matched := false
			for t in terms {
				if c, ok := lc[t]; ok {
					score += (1 + math.ln(f64(c))) * idf[t] * 2
					matched = true
				}
			}
			if matched {
				append(&hits, Tf_Idf_Hit{path = d.rel, line = li + 1, score = score, text = strings.trim_space(line)})
				if len(hits) >= 400 {
					break
				}
			}
		}
	}
	// insertion sort desc (hit lists are modest)
	for i in 1..<len(hits) {
		for j := i; j > 0 && hits[j].score > hits[j - 1].score; j -= 1 {
			hits[j], hits[j - 1] = hits[j - 1], hits[j]
		}
	}
	if len(hits) > limit {
		return hits[:limit]
	}
	return hits[:]
}

tfidf_format_hits :: proc(hits: []Tf_Idf_Hit) -> string {
	b := strings.builder_make()
	for h in hits {
		text := h.text
		if len(text) > 200 {
			text = text[:200]
		}
		fmt.sbprintf(&b, "%s:%d (score %.2f): %s\n", h.path, h.line, h.score, text)
	}
	return strings.to_string(b)
}
