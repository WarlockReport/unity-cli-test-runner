# 役割: 利用者が書いたテスト名と Mode から、流すクラス・メソッドを test list の内容だけで確定する。
#       名前は推測で補わない。確定できない名前は、理由と候補を返して流す対象に入れない。
#       メッセージの文面や終了コードは呼び出し元が決める（この部品に副作用は無い）。
#
# 使い方: jq -s --argjson names '["FooTest"]' --arg mode '' -f resolve-test-names.jq <一覧>
#
# 入力:
#   標準入力   … test list --json の出力（1 行 1 件。FullName・Mode・Assembly を使う）。両 Mode 分をつないで -s で渡す
#   $names     … 名前の配列。各要素はカンマ区切りでもよい（引用符と括弧の外のカンマだけが区切り）
#   $mode      … "EditMode"・"PlayMode"・""（指定なし）
#
# 出力の形:
#   {"groups":   [{"mode":"EditMode","names":[<クラスかメソッドの FullName>]}],  … EditMode、PlayMode の順。重複なし
#                 クラスに当たった名前はクラスの FullName（Unity の照合は配下の全テストに効き、[Explicit] は Skipped になる）、
#                 メソッドに当たった名前はメソッドの FullName（引数なし。名指しなので [Explicit] も実行される）
#    "resolved": [<確定できた名前（利用者が書いたまま）>],
#    "problems": [{"name":<名前>,"reason":<理由>,"candidates":["<FullName>（<Mode>）"]}],
#    "notes":    [<補足の文>]}
#
# クラスの指定では、入れ子のクラス（FullName は「外側+内側」）のテストは流れない（実地検証済み、2027-01-01、EditMode）。
#   流す対象には足さず、同じ依頼で指定されていない入れ子のクラスを notes に出す。1 件も流さない（problems がある）ときは出さない
#
# reason の一覧:
#   not-found             … どこにも無い（candidates は、大文字小文字を無視して名前を含むクラスを 10 件まで）
#   ambiguous             … 末尾の一致が複数のクラス・メソッドに当たる
#   both-modes            … 同じ名前が両方の Mode にあり、$mode の指定が無い
#   mode-mismatch         … $mode には無く、別の Mode にある
#   namespace             … 名前空間の名前
#   assembly              … アセンブリの名前
#   parameterized-fixture … 名前では流せないものに当たる。引数付きのフィクスチャ、引数を外せないテストだけのクラスやメソッド、
#                           カンマを含む名前（流す側がカンマで分割する）。フィクスチャ以外は notes に理由を出す
#
# 照合の順序（大文字小文字を区別し、「.」の境界で照合する。先に当たった段で決める）:
#   1. メソッドの FullName と完全一致
#   2. クラスの FullName と完全一致
#   3. 末尾の一致（当たったクラスまたはメソッドが 1 つのときだけ採用する）
#   $mode があるときは、先にその Mode に絞って 1〜3 を試し、0 件なら全体で引き直して mode-mismatch かを決める。
#
# 引数の外し方: 二重引用符の文字列と一重引用符の文字（NUnit が char の引数を表示する形）を、左から 1 回の走査で
#   1 文字に置き換え、内側から (…) を 1 つの印に畳む。
#   印の直後に「.」があれば引数付きのフィクスチャ。無ければ末尾の印を外したものがメソッド、その最後の「.」より前がクラス。
#   閉じていない引用符や対応しない括弧があると、括弧か印が残る。外した結果が空白や「.」で終わる（表示名の
#   「add (small)」など）と、メソッド名としてありえない。どちらも「引数を外せない」とし、崩れた名前は流さない。
#
# 一覧だけでは見分けられない限界（表示名は TestCase の TestName・SetName）:
#   ・「works(1)」という表示名は、メソッド works の引数付きのケースに見える
#   ・表示名に「.」を含むテストは、途中までがクラス名に見える。そういうテストしか無いクラスは、クラス名では見つからず止まる

# 畳んだ (…) を表す印（テスト名に現れない制御文字）
def mark: "\u0001";

def has_paren: contains("(") or contains(")");

# 二重引用符の文字列（\" は文字列の一部）と、一重引用符の文字（'(' や '\'' や '\n'）の正規表現。
# 必ず 1 つの選択肢にまとめて左から走査する（別々に置き換えると、'"' が文字列の始まりに、
# "it's" の中の ' が文字の始まりに見える）
def quoted: "\"(?:\\\\.|[^\"\\\\])*\"|'(?:\\\\(?:u[0-9A-Fa-f]{4}|x[0-9A-Fa-f]{1,4}|.)|[^'\\\\])'";

# 引用符で囲まれた部分を 1 文字にしてから、括弧を内側から印に畳む
def fold_args:
  if has_paren then
    gsub(quoted; "S")
    | until(test("\\([^()]*\\)") | not; gsub("\\([^()]*\\)"; mark))
  else . end;

# 最後の「.」より前（無ければ空）
def parent: split(".") | .[:-1] | join(".");

# test list の 1 件を、照合に使う {class, method} の読み方に分ける。
# kind は ok（そのまま流せる）・fixture（引数付きのフィクスチャ）・broken（引数を外せない）
def readings:
  . as $t
  | (.FullName | fold_args) as $f
  | {mode: $t.Mode, raw: $t.FullName} as $base
  | (if $f | contains(mark + ".") then
       {kind: "fixture", method: ($f | gsub(mark; ""))}
     else
       {kind: "ok", method: ($f | sub(mark + "$"; ""))}
     end) as $r
  | if ($r.method | has_paren or contains(mark) or test("(\\s|\\.)$")) then
      # 崩れた場合は、最初の括弧より前だけを手がかりにする。メソッドとも、フィクスチャのクラス名とも読めるので、
      # 両方で当たるようにして、どちらの指定でも必ず止まるようにする
      ($f | [splits("[()\u0001]")] | .[0]) as $p
      | $base + {kind: "broken", method: $p, class: ($p | parent)},
        ($f | ltrimstr($p) | capture("\\.(?<m>[^.()\u0001'\"]+)\u0001?$")
          | $base + {kind: "broken", method: ($p + "." + .m), class: $p})
    else
      $base + $r + {class: ($r.method | parent)}
    end;

# 引用符と括弧の外にあるカンマで区切る
def split_names:
  reduce scan(quoted + "|[^\"'(),]+|[\\s\\S]") as $tok
    ({parts: [], cur: "", depth: 0};
      if $tok == "," and .depth == 0 then .parts += [.cur] | .cur = ""
      else
        .cur += $tok
        | if $tok == "(" then .depth += 1 elif $tok == ")" then .depth -= 1 else . end
      end)
  | (.parts + [.cur])[]
  | gsub("^\\s+|\\s+$"; "")
  | select(. != "");

# 読み方の一覧から、名前に当たる対象を返す: [{type: "class"|"method", full: <FullName>, rs: [当たった読み方]}]
def lookup($name; $methods_only):
  . as $set
  | ("." + $name) as $tail
  | [$set[] | select(.method == $name)] as $m
  | if ($m | length) > 0 then [{type: "method", full: $name, rs: $m}]
    else
      (if $methods_only then [] else [$set[] | select(.class == $name)] end) as $c
      | if ($c | length) > 0 then [{type: "class", full: $name, rs: $c}]
        else
          [ ($set[] | select(.method | endswith($tail)) | {key: ["method", .method], r: .}),
            (if $methods_only then empty
             else $set[] | select(.class | endswith($tail)) | {key: ["class", .class], r: .} end) ]
          | group_by(.key)
          | map({type: .[0].key[0], full: .[0].key[1], rs: map(.r)})
        end
    end;

# 引数付きのフィクスチャがあるか、そのまま流せるテストが 1 つも無いクラス。クラスの名前では流せない
def is_unrunnable_class: any(.[]; .kind == "fixture") or (any(.[]; .kind == "ok") | not);

# 名前の一覧を、候補の表示と同じ 10 件までで省いてつなぐ
def listed: (.[:10] | join("、")) + (if length > 10 then "、ほか \(length - 10) 件" else "" end);

# クラスに当たった名前 1 つについて、指定されていない入れ子のクラスを知らせる文を返す。$selected は、流す対象の一覧
def nested_notes($all; $selected):
  . as {$name, selected: {$mode, $full}}
  | ($full + "+") as $prefix
  | [$all[] | select(.mode == $mode and (.class | startswith($prefix)))
      # 表示名に「.」を含むテストは、クラス名を長く読み違えている。入れ子のクラスの名前に「.」は無いので、そこで切る
      | .class |= $prefix + (ltrimstr($prefix) | split(".")[0])]
  | group_by(.class)
  | map({full: .[0].class, unrunnable: (is_unrunnable_class or (.[0].class | contains(",")))})
  | map(select(.full as $nested | any($selected[]; .mode == $mode and .full == $nested) | not))
  | (map(select(.unrunnable | not) | .full) | select(. != [])
      | "\($name): 入れ子のクラスは含みません（\(listed)）。流すときは、この名前を指定してください"),
    (map(select(.unrunnable) | .full) | select(. != [])
      | "\($name): 入れ子のクラスは含みません（\(listed)）。引数付きのフィクスチャなどのため、名前では流せません");

# 候補の表示
def labeled($full; $mode): "\($full)（\($mode)）";

def candidates:
  [ .[] | .full as $full | (.rs | map(.mode) | unique)[] as $mo | labeled($full; $mo) ];

# 利用者が書いた名前 1 つを照合する。pool は読み方の一覧
def match_name($pool; $name):
  ($name | fold_args) as $f
  | ($name | has_paren) as $paren
  | ($f | contains(mark + ".")) as $fixture_form
  | ($paren and ($fixture_form | not) and ($f | endswith(mark))) as $with_args
  | (if $fixture_form then $f | gsub(mark; "")
     elif $with_args then $f | sub(mark + "$"; "")
     elif $paren then $f
     else $name end) as $key
  | if $fixture_form then
      # フィクスチャの形で書かれた名前は、引数付きのフィクスチャにだけ当てる
      {forced: true, targets: ($pool | map(select(.kind != "ok")) | lookup($key; false))}
    elif $with_args then
      # 引数付きの名前はメソッドにだけ当てる（クラス全体に広げない）
      ($pool | lookup($key; true)) as $t
      | if ($t | length) > 0 then {forced: false, targets: $t, widened: ($name | endswith("()") | not)}
        else {forced: true, targets: ($pool | map(select(.kind != "ok")) | lookup($key; false))} end
    else
      {forced: false, targets: ($pool | lookup($key; false))}
    end;

def resolve($all; $name):
  (if $mode == "" then $all else $all | map(select(.mode == $mode)) end) as $pool
  | match_name($pool; $name) as $hit
  | $hit.targets as $t
  | def problem($reason; $cands): {name: $name, problem: {name: $name, reason: $reason, candidates: $cands}};
  if ($t | length) == 0 then
    (if $mode == "" then [] else match_name($all; $name).targets end) as $other
    | if ($other | length) > 0 then problem("mode-mismatch"; $other | candidates)
      elif any($all[]; .assembly == $name) then problem("assembly"; [])
      elif any($all[]; .class | parent | . == $name or startswith($name + ".")) then problem("namespace"; [])
      else
        ($name | ascii_downcase) as $low
        | problem("not-found";
            [$all[] | select(.class | ascii_downcase | contains($low)) | labeled(.class; .mode)] | unique | .[:10])
      end
  elif ($t | length) > 1 then problem("ambiguous"; $t | candidates)
  else
    $t[0] as {$type, $full, $rs}
    # クラスは、ノードごと流すので、そのまま流せるテストが 1 つでもあれば引数を外せないものが混ざっていてもよい。
    # 引数付きのフィクスチャがあるときと、メソッドに引数を外せないものがあるときは止める
    | (if $type == "class" then $rs | is_unrunnable_class
       else any($rs[]; .kind != "ok") end) as $unrunnable
    | if $hit.forced or $unrunnable then
        problem("parameterized-fixture"; [$rs[] | labeled(.raw; .mode)] | unique | .[:10])
        + (if any($rs[]; .kind == "broken") then
             {note: "\($name) は引数を外せないテスト（閉じていない引用符、対応しない括弧、括弧の前に空白がある表示名など）のため、名前では流せません"}
           else {} end)
      elif ($rs | map(.mode) | unique | length) > 1 then problem("both-modes"; $t | candidates)
      elif $full | contains(",") then
        problem("parameterized-fixture"; $t | candidates)
        + {note: "\($name) はカンマを含む名前（\($full)）になるため、名前では流せません"}
      else
        {name: $name, selected: {type: $type, mode: $rs[0].mode, full: $full}}
        + (if $hit.widened then {note: "\($name) はメソッドの全ケースを流します"} else {} end)
      end
  end;

(if all(.[]; type == "object" and (.FullName | type) == "string" and (.Mode | type) == "string") then .
 else error("unexpected test list shape") end)
| [.[] | .Assembly as $a | readings + {assembly: $a}] as $all
| (reduce ($names[] | split_names) as $n ([]; if index([$n]) then . else . + [$n] end)) as $wanted
| [$wanted[] as $n | resolve($all; $n)] as $results
| [$results[] | .selected // empty] as $selected
| {
    groups: [ ("EditMode", "PlayMode") as $mo
              | [$selected[] | select(.mode == $mo) | .full] | unique
              | select(length > 0)
              | {mode: $mo, names: .} ],
    resolved: [$results[] | select(.selected) | .name],
    problems: [$results[] | .problem // empty],
    notes: ([$results[] | .note // empty]
            + (if any($results[]; .problem) then []
               else [$results[] | select(.selected.type == "class") | nested_notes($all; $selected)] end))
  }
