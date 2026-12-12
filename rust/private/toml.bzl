"""A TOML reader, for the manifests and lockfiles of Cargo.

Starlark has no TOML decoder (https://github.com/bazelbuild/bazel/issues/27659)
and no recursion, so a value is read by turning its tokens into JSON, which
`json.decode` nests for us, and the document by walking its statements.

What Cargo writes and what people write in a `Cargo.toml` is covered: tables
and arrays of tables, dotted and quoted keys, strings of all four kinds,
integers, floats, booleans, arrays and inline tables. Dates come out as
strings, and the escapes of a multi-line string are left as written.
"""

_WHITESPACE = " \t\r"
_BARE_END = " \t\r\n,]}=#"

def _skip(text, i, newlines):
    """The index of the next character which is not blank space, or a comment or line break when `newlines` is set."""
    n = len(text)
    for _ in range(n):
        if i >= n:
            return n
        c = text[i]
        if c in _WHITESPACE or (newlines and c == "\n"):
            i += 1
        elif newlines and c == "#":
            end = text.find("\n", i)
            i = n if end == -1 else end
        else:
            return i
    return i

def _end_of_basic_string(text, i):
    """The index of the quote closing the basic string opening at `i`."""
    n = len(text)
    j = i + 1
    for _ in range(n):
        if j >= n:
            break
        c = text[j]
        if c == "\\":
            j += 2
        elif c == "\"":
            return j
        else:
            j += 1
    fail("Unterminated string in TOML: {}".format(text[i:i + 40]))

def _string(text, i):
    """Reads the string opening at `i`.

    Args:
        text (str): The document.
        i (int): The index of the opening quote.

    Returns:
        tuple: The string as JSON and the index after it.
    """
    quote = text[i]
    if text[i:i + 3] == quote * 3:
        end = text.find(quote * 3, i + 3)
        if end == -1:
            fail("Unterminated multi-line string in TOML: {}".format(text[i:i + 40]))

        # A line break right after the opening quotes is not part of the string.
        content = text[i + 3:end]
        if content.startswith("\r\n"):
            content = content[2:]
        elif content.startswith("\n"):
            content = content[1:]
        return json.encode(content), end + 3
    if quote == "'":
        end = text.find("'", i + 1)
        if end == -1:
            fail("Unterminated string in TOML: {}".format(text[i:i + 40]))
        return json.encode(text[i + 1:end]), end + 1

    # The escapes of a basic string are JSON's.
    end = _end_of_basic_string(text, i)
    return text[i:end + 1], end + 1

def _scalar(token):
    """A bare value, as JSON."""
    if token in ("true", "false"):
        return token
    number = token.replace("_", "").removeprefix("+")
    digits = number.removeprefix("-")
    if digits.startswith("0x"):
        return str(int(number, 16))
    if digits.startswith("0o"):
        return str(int(number.replace("0o", ""), 8))
    if digits.startswith("0b"):
        return str(int(number.replace("0b", ""), 2))
    if digits and digits[0].isdigit() and not [c for c in digits.elems() if c not in "0123456789.eE+-"]:
        # A date has dashes where a number has none but in its exponent.
        if "-" not in digits.lower().replace("e-", ""):
            return number

    # A date or time, `inf` or `nan`: kept as written.
    return json.encode(token)

def _value(text, i):
    """Reads the value starting at or after `i`.

    Args:
        text (str): The document.
        i (int): An index after the `=` of a key.

    Returns:
        tuple: The decoded value and the index after it.
    """
    n = len(text)
    out = []
    open_brackets = []
    for _ in range(n + 1):
        i = _skip(text, i, newlines = bool(open_brackets))
        if i >= n:
            fail("Unterminated value in TOML")
        c = text[i]
        if c in "\"'":
            encoded, i = _string(text, i)
            out.append(encoded)
        elif c in "[{":
            out.append(c)
            open_brackets.append(c)
            i += 1
            continue
        elif c in "]}":
            # JSON takes no trailing comma.
            if out[-1] == ",":
                out.pop()
            out.append(c)
            open_brackets.pop()
            i += 1
        elif c == ",":
            out.append(",")
            i += 1
            continue
        elif c == "=":
            out.append(":")
            i += 1
            continue
        else:
            end = i
            for end in range(i, n + 1):
                if end == n or text[end] in _BARE_END:
                    break
            token = text[i:end]
            i = end

            # A bare word before `=` is a key of an inline table.
            follows = _skip(text, i, newlines = False)
            if open_brackets and open_brackets[-1] == "{" and follows < n and text[follows] == "=":
                if "." in token:
                    fail("Dotted keys in inline tables are not supported: {}".format(token))
                out.append(json.encode(token))
                continue
            out.append(_scalar(token))
        if not open_brackets:
            return json.decode("".join(out)), i
    fail("Unterminated value in TOML")

def _key_path(text):
    """The parts of a dotted key, quoted parts unquoted."""
    parts = []
    n = len(text)
    i = 0
    for _ in range(n + 1):
        i = _skip(text, i, newlines = False)
        if i >= n:
            break
        c = text[i]
        if c == ".":
            i += 1
        elif c in "\"'":
            encoded, i = _string(text, i)
            parts.append(json.decode(encoded))
        else:
            end = i
            for end in range(i, n + 1):
                if end == n or text[end] in ". \t":
                    break
            parts.append(text[i:end])
            i = end
    if not parts:
        fail("Empty key in TOML")
    return parts

def _end_of_key(text, i, terminator):
    """The index of `terminator` ending the key or table name starting at `i`, outside any quotes."""
    n = len(text)
    for _ in range(n + 1):
        if i >= n:
            break
        c = text[i]
        if c in "\"'":
            _, i = _string(text, i)
        elif c == terminator:
            return i
        elif c == "\n":
            break
        else:
            i += 1
    fail("Expected `{}` in TOML".format(terminator))

def _table(parent, key):
    """The table at `key` of `parent`, created if absent: the last one of an array of tables."""
    child = parent.setdefault(key, {})
    if type(child) == "list":
        child = child[-1]
    if type(child) != "dict":
        fail("`{}` is both a value and a table in TOML".format(key))
    return child

def toml_decode(text):
    """Decodes a TOML document.

    Args:
        text (str): The document.

    Returns:
        dict: The document's tables, as `json.decode` would return its JSON equivalent.
    """
    root = {}
    current = root
    n = len(text)
    i = 0
    for _ in range(n + 1):
        i = _skip(text, i, newlines = True)
        if i >= n:
            break
        if text[i] == "[":
            is_array = text[i:i + 2] == "[["
            start = i + (2 if is_array else 1)
            end = _end_of_key(text, start, "]")
            path = _key_path(text[start:end])
            current = root
            for part in path[:-1]:
                current = _table(current, part)
            if is_array:
                tables = current.setdefault(path[-1], [])
                tables.append({})
                current = tables[-1]
            else:
                current = _table(current, path[-1])
            i = end + (2 if is_array else 1)
        else:
            end = _end_of_key(text, i, "=")
            path = _key_path(text[i:end])
            table = current
            for part in path[:-1]:
                table = _table(table, part)
            table[path[-1]], i = _value(text, end + 1)
    return root
