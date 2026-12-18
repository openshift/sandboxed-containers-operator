// Command verify-cache-scope checks that every type watched by a controller is
// classified, and that types marked scoped are restricted in the manager cache.
package main

import (
	"fmt"
	"go/ast"
	"go/parser"
	"go/token"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
)

const (
	controllersDir = "controllers"
	managerFile    = "cmd/manager/main.go"
)

// Watched types must be classified here.
//
//	scoped: cache restricted by a Namespaces entry in cmd/manager/main.go ByObject
//	allowed: intentionally cluster-wide or low cardinality
var classification = map[string]string{
	"appsv1.Deployment":              "scoped",
	"corev1.ConfigMap":               "scoped",
	"corev1.Secret":                  "scoped",
	"corev1.Service":                 "scoped",
	"networkingv1.NetworkPolicy":     "scoped",
	"configv1.APIServer":             "allowed", // singleton
	"consolev1.ConsolePlugin":        "allowed", // cluster-scoped
	"corev1.Node":                    "allowed", // node events
	"corev1.Pod":                     "allowed", // metrics collector
	"kataconfigurationv1.KataConfig": "allowed", // few objects
	"mcfgv1.MachineConfigPool":       "allowed", // cluster-scoped, few
	"nodeapi.RuntimeClass":           "allowed", // cluster-scoped, few
	"operatorv1.Console":             "allowed", // singleton
}

type watch struct {
	key  string
	file string
	line int
}

func main() {
	fset := token.NewFileSet()

	watches, errs := scanWatches(fset)
	cache, err := scanCache(fset)
	if err != nil {
		fatal(err)
	}
	errs = append(errs, check(watches, cache)...)

	if len(errs) > 0 {
		sort.Strings(errs)
		fmt.Fprintln(os.Stderr, "cache scope check failed:")
		for _, e := range errs {
			fmt.Fprintln(os.Stderr, "  "+e)
		}
		fmt.Fprintln(os.Stderr, "\nclassify new watch types in hack/verify-cache-scope/main.go")
		os.Exit(1)
	}

	fmt.Printf("cache scope check passed: %d watched types\n", len(uniqueKeys(watches)))
}

func scanWatches(fset *token.FileSet) ([]watch, []string) {
	files, err := filepath.Glob(filepath.Join(controllersDir, "*.go"))
	if err != nil {
		fatal(err)
	}

	var watches []watch
	var errs []string
	for _, path := range files {
		if strings.HasSuffix(path, "_test.go") {
			continue
		}
		file, err := parser.ParseFile(fset, path, nil, 0)
		if err != nil {
			fatal(err)
		}
		for _, decl := range file.Decls {
			fn, ok := decl.(*ast.FuncDecl)
			if !ok || fn.Body == nil {
				continue
			}
			ast.Inspect(fn.Body, func(n ast.Node) bool {
				call, ok := n.(*ast.CallExpr)
				if !ok {
					return true
				}
				sel, ok := call.Fun.(*ast.SelectorExpr)
				if !ok {
					return true
				}
				switch sel.Sel.Name {
				case "For", "Watches", "Owns":
				default:
					return true
				}
				if len(call.Args) == 0 {
					return true
				}
				pos := fset.Position(sel.Sel.Pos())
				key := resolve(call.Args[0], fn)
				if key == "" {
					errs = append(errs, fmt.Sprintf("%s:%d cannot resolve watch type", pos.Filename, pos.Line))
					return true
				}
				watches = append(watches, watch{key: key, file: pos.Filename, line: pos.Line})
				return true
			})
		}
	}
	return watches, errs
}

func scanCache(fset *token.FileSet) (map[string]bool, error) {
	file, err := parser.ParseFile(fset, managerFile, nil, 0)
	if err != nil {
		return nil, err
	}

	// key -> the ByObject config has a Namespaces entry
	entries := map[string]bool{}
	for _, decl := range file.Decls {
		fn, ok := decl.(*ast.FuncDecl)
		if !ok || fn.Body == nil {
			continue
		}
		ast.Inspect(fn.Body, func(n ast.Node) bool {
			lit, ok := n.(*ast.CompositeLit)
			if !ok {
				return true
			}
			for _, elt := range lit.Elts {
				kv, ok := elt.(*ast.KeyValueExpr)
				if !ok {
					continue
				}
				if id, ok := kv.Key.(*ast.Ident); !ok || id.Name != "ByObject" {
					continue
				}
				byObject, ok := kv.Value.(*ast.CompositeLit)
				if !ok {
					continue
				}
				for _, entry := range byObject.Elts {
					pair, ok := entry.(*ast.KeyValueExpr)
					if !ok {
						continue
					}
					key := resolve(pair.Key, fn)
					if key == "" {
						continue
					}
					entries[key] = hasNamespaces(pair.Value)
				}
			}
			return true
		})
	}
	return entries, nil
}

func check(watches []watch, cache map[string]bool) []string {
	var errs []string
	seen := map[string]bool{}
	for _, w := range watches {
		if seen[w.key] {
			continue
		}
		seen[w.key] = true
		switch classification[w.key] {
		case "scoped":
			hasNamespaces, ok := cache[w.key]
			if !ok {
				errs = append(errs, fmt.Sprintf("%s: watched at %s:%d, missing from ByObject", w.key, w.file, w.line))
			} else if !hasNamespaces {
				errs = append(errs, fmt.Sprintf("%s: watched at %s:%d, ByObject has no Namespaces", w.key, w.file, w.line))
			}
		case "allowed":
		default:
			errs = append(errs, fmt.Sprintf("%s: watched at %s:%d, not classified", w.key, w.file, w.line))
		}
	}
	return errs
}

func resolve(expr ast.Expr, fn *ast.FuncDecl) string {
	switch e := unparen(expr).(type) {
	case *ast.CompositeLit:
		switch t := e.Type.(type) {
		case *ast.SelectorExpr:
			if id, ok := t.X.(*ast.Ident); ok {
				return id.Name + "." + t.Sel.Name
			}
		case *ast.Ident:
			return t.Name
		}
	case *ast.Ident:
		if kind := gvkKind(fn, e.Name); kind != "" {
			return "unstructured:" + kind
		}
	}
	return ""
}

func unparen(expr ast.Expr) ast.Expr {
	for {
		switch e := expr.(type) {
		case *ast.UnaryExpr:
			expr = e.X
		case *ast.ParenExpr:
			expr = e.X
		default:
			return expr
		}
	}
}

// gvkKind returns the Kind set by ident.SetGroupVersionKind(...) in fn.
func gvkKind(fn *ast.FuncDecl, ident string) string {
	kind := ""
	ast.Inspect(fn.Body, func(n ast.Node) bool {
		if kind != "" {
			return false
		}
		call, ok := n.(*ast.CallExpr)
		if !ok {
			return true
		}
		sel, ok := call.Fun.(*ast.SelectorExpr)
		if !ok || sel.Sel.Name != "SetGroupVersionKind" || len(call.Args) != 1 {
			return true
		}
		if id, ok := sel.X.(*ast.Ident); !ok || id.Name != ident {
			return true
		}
		lit, ok := call.Args[0].(*ast.CompositeLit)
		if !ok {
			return true
		}
		for _, elt := range lit.Elts {
			kv, ok := elt.(*ast.KeyValueExpr)
			if !ok {
				continue
			}
			if key, ok := kv.Key.(*ast.Ident); !ok || key.Name != "Kind" {
				continue
			}
			if value, ok := kv.Value.(*ast.BasicLit); ok && value.Kind == token.STRING {
				if s, err := strconv.Unquote(value.Value); err == nil {
					kind = s
				}
			}
		}
		return true
	})
	return kind
}

func hasNamespaces(expr ast.Expr) bool {
	cfg, ok := unparen(expr).(*ast.CompositeLit)
	if !ok {
		return false
	}
	for _, elt := range cfg.Elts {
		kv, ok := elt.(*ast.KeyValueExpr)
		if !ok {
			continue
		}
		if id, ok := kv.Key.(*ast.Ident); ok && id.Name == "Namespaces" {
			return true
		}
	}
	return false
}

func uniqueKeys(watches []watch) map[string]bool {
	keys := map[string]bool{}
	for _, w := range watches {
		keys[w.key] = true
	}
	return keys
}

func fatal(err error) {
	fmt.Fprintln(os.Stderr, "cache scope check:", err)
	os.Exit(1)
}
