{
  python3,
  writeShellScriptBin,
}: let
  python = python3.withPackages (ps: [ps.tree-sitter-language-pack]);
in
  writeShellScriptBin "claude-comment-review" ''
    exec ${python}/bin/python3 ${./claude-comment-review.py} "$@"
  ''
