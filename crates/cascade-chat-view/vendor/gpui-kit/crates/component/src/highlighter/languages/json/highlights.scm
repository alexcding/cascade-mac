(comment) @comment

(string) @string
(escape_sequence) @string.escape

(number) @number

(pair key: (string) @attribute)

[
  (true)
  (false)
] @boolean

(null) @constant.builtin

[
  ","
  ":"
  "{"
  "}"
  "["
  "]"
] @punctuation
