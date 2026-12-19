#!/usr/bin/env bash
# test-version.sh — tests for next-version.sh and tag-build.sh. No network: a
# local git repo is the remote, a fake curl is the registry.
set -euo pipefail
H="$(cd "$(dirname "$0")" && pwd)"; T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export HOME="$T" GIT_CONFIG_GLOBAL=/dev/null GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
for v in $(env | sed -nE "s/^((CI|GITHUB|GITLAB|COREWAF)[A-Za-z0-9_]*)=.*/\1/p"); do unset "$v"; done
mkdir "$T/bin"; echo '[]' > "$T/regtags"
cat > "$T/bin/curl" <<EOC
#!/bin/bash
o=""; while [ \$# -gt 0 ]; do case "\$1" in -o) o="\$2"; shift;; -w) w=1; shift;; esac; u="\$1"; shift; done
case "\$u" in */tags/list*) printf '{"tags":%s}' "\$(cat $T/regtags)" > "\$o"; printf 200 ;; *) printf 'HTTP/2 200\r\n' ;; esac
EOC
chmod +x "$T/bin/curl"; export PATH="$T/bin:$PATH"
git init -q --bare -b main "$T/remote"; git init -q -b main "$T/w"; cd "$T/w"; git remote add origin "$T/remote"
echo 0.1 > VERSION; c() { git commit -q --allow-empty -m "$1"; }
git add VERSION; c one; git tag img/0.1.8; c two; git push -q origin main --tags
fails=0
is() { local want="$1" what="$2"; shift 2; local got; got=$(env "$@" bash "$H/next-version.sh" reg img 2>"$T/err") || got="FAILED"; if [ "$got" = "$want" ]; then echo "ok   $what: $got"; else echo "FAIL $what: got $got, want $want"; cat "$T/err"; fails=$((fails+1)); fi; }
tagged() { local want="$1" what="$2" v="$3"; shift 3; local got=ok; env "$@" bash "$H/tag-build.sh" img "$v" >"$T/out" 2>&1 || got=refused; if [ "$got" = "$want" ]; then echo "ok   $what: $got"; else echo "FAIL $what: $got, want $want"; cat "$T/out"; fails=$((fails+1)); fi; }
GH="GITHUB_ACTIONS=true"; M="GITHUB_REF=refs/heads/main"; TP="GITLAB_CI=true COREWAF_VERSION_LABEL=tp CI_DEFAULT_BRANCH=main"; s() { git rev-parse --short=7 HEAD; }
is 0.1.9 "GitHub main" $GH $M
is "0.1.9-dev.g$(s)" "GitHub branch" $GH GITHUB_REF=refs/heads/x
is "0.1.9-dev.g$(s)" "GitHub pull request" $GH GITHUB_REF=refs/pull/1/merge
is "0.1.9-dev.g$(s)" "laptop" A=1
is 0.1.9-tp.1 "customer main" $TP CI_COMMIT_BRANCH=main
is "0.1.9-tp.dev.g$(s)" "customer branch" $TP CI_COMMIT_BRANCH=x
is FAILED "customer without label" GITLAB_CI=true CI_COMMIT_BRANCH=main CI_DEFAULT_BRANCH=main
is FAILED "label dev" GITLAB_CI=true COREWAF_VERSION_LABEL=dev CI_COMMIT_BRANCH=main CI_DEFAULT_BRANCH=main
git push -q origin HEAD:refs/tags/img/0.1.9-tp.4
is 0.1.9-tp.4 "customer main, already numbered" $TP CI_COMMIT_BRANCH=main
c three; is 0.1.9-tp.5 "customer main, next" $TP CI_COMMIT_BRANCH=main
is 0.1.9 "customer tags do not move the official number" $GH $M
echo '["0.1.8","0.1.9-tp.7","0.1.9-dev.gabc"]' > "$T/regtags"
is 0.1.9-tp.8 "customer registry is ahead" $TP CI_COMMIT_BRANCH=main
is 0.1.9 "labeled images do not move the official number" $GH $M
is 0.1.9-acme.1 "second customer does not clash" GITLAB_CI=true COREWAF_VERSION_LABEL=acme CI_DEFAULT_BRANCH=main CI_COMMIT_BRANCH=main
echo '[]' > "$T/regtags"
git checkout -q img/0.1.8; is 0.1.8 "customer builds official code: same number" $TP CI_COMMIT_BRANCH=main
is 0.1.8 "GitHub main rebuild reuses the number" $GH $M
git checkout -q main; git push -q origin HEAD:refs/tags/img/0.1.9; git push -q origin HEAD:main; c four
is 0.1.10-tp.1 "customer continues after the next official" $TP CI_COMMIT_BRANCH=main
git push -q origin main; git clone -q --depth 1 "file://$T/remote" "$T/shallow"; cd "$T/shallow"
is 0.1.10-tp.1 "shallow clone" $TP CI_COMMIT_BRANCH=main
cd "$T/w"; echo 0.2 > VERSION; is 0.2.0 "new minor, GitHub main" $GH $M; is 0.2.0-tp.1 "new minor, customer" $TP CI_COMMIT_BRANCH=main; echo 0.1 > VERSION
tagged refused "customer may not tag a plain version" 0.1.10 $TP CI_SERVER_HOST=h CI_PROJECT_PATH=p CI_PUSH_TOKEN=x
tagged refused "GitHub branch may not tag a plain version" 0.1.10 $GH GITHUB_REF=refs/heads/x
tagged ok "GitHub main tags a plain version" 0.1.10 $GH $M
tagged ok "dev needs no tag" 0.1.10-dev.gabc1234 $GH GITHUB_REF=refs/heads/x
git checkout -q img/0.1.8; tagged ok "customer rebuilds an official version" 0.1.8 COREWAF_TAG_REMOTE="$T/remote" COREWAF_VERSION_LABEL=tp; git checkout -q main
tagged refused "official number of another commit" 0.1.8 COREWAF_TAG_REMOTE="$T/remote" COREWAF_VERSION_LABEL=tp
tagged refused "customer may not invent an official number" 0.1.99 COREWAF_TAG_REMOTE="$T/remote" COREWAF_VERSION_LABEL=tp
tagged ok "customer number is tagged" 0.1.10-tp.1 COREWAF_TAG_REMOTE="$T/remote"
git ls-remote --tags "$T/remote" | grep -q 'img/0.1.10-tp.1$' || { echo "FAIL tag missing"; fails=$((fails+1)); }
tagged refused "odd version" 0.1.10-TP_1 $GH $M
git ls-remote --tags "$T/remote" | grep -q dev && { echo "FAIL dev tag pushed"; fails=$((fails+1)); } || true
[ "$fails" = 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
