# Neovim — mini.surround

Grammar: `action` + `target`.   Everything dot-repeats.

## Actions

    sa   add — takes a textobject, then a target: saiw)
    sa   in visual mode: surrounds the selection
    sd   delete surrounding
    sr   replace surrounding (old target, then new)
    sf   find right edge
    sF   find left edge
    sh   highlight surrounding briefly

## Targets

    ) ] } >    the bracket, tight
    ( [ { <    the bracket, padded with spaces
    b          any bracket: ( [ {
    q          any quote: ' " `
    t          tag — prompts for the name on replace/add
    f          function call — prompts for the name
    ?          prompt for left + right yourself
    other      the character itself: _ * |

## Examples

    saiw)       word      → (word)
    saiw(       word      → ( word )
    sa$"        to end of line, in double quotes
    sdq         "word"    → word
    sr'"        'word'    → "word"
    sr)t div⏎   (x)       → <div>x</div>
    sdf         fn(x)     → x
    srf log⏎    fn(x)     → log(x)
    saiw? **⏎**⏎ word     → **word**
    sdt         drop the surrounding tag

## Which one, when there are several

    2sd)    count: the 2nd surrounding outwards
    sdn)    next — the one after the cursor
    sdl)    last — the one before the cursor
    2sfnt   combine: 2nd next tag, find its right edge
    srln)   prefix order is action, count, n/l, target

