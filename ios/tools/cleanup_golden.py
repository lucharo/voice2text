#!/usr/bin/env python3
"""Write the golden fixture the Swift cleanup port (V2TCleanup) is tested against, from the real Python in
v2t/backends.py. Run from the repo root and commit the output:

    uv run python ios/tools/cleanup_golden.py

Every case records the Python inputs and outputs; the Swift tests assert byte-for-byte equality. Hand-written
cases cover each branch of keep_spoken_words in English and Spanish; a seeded fuzz adds edit shapes nobody
thought of. A table of the code points Python's `\\w` and `str.isdigit()` accept pins the Unicode semantics.
"""
import difflib
import json
import random
import re
import sys
import unicodedata
from pathlib import Path

from v2t import backends

OUT = Path(__file__).resolve().parents[1] / "Packages/V2TKeyboardCore/Tests/V2TCleanupTests/golden.json"

VOCAB = ["Claude", "Claude Code", "Codex", "GPT-4", "5.1"]
NFD_CAFE = unicodedata.normalize("NFD", "café")

# (raw, clean, vocabulary)
KEEP = [
    # the Python suite's cases (tests/test_smoke.py)
    *[(r, c, ["Claude", "Claude Code"]) for r, c in [
        ("send three red boxes tomorrow", "Send 3 blue boxes tomorrow."),
        ("it says twenty five percent", "It said 25%."),
        ("send three red boxes tomorrow", "Send 3 boxes tomorrow."),
        ("she says", "She said."),
        ("ship it", "Ship it to Claude."),
        ("we think it is", "We think it's."),
        ("send clod the report today", "Send Claude today."),
        ("clock code is great", "Claude Code is great."),
        ("she leaves clod stays", "She left. Claude stays."),
        ("send clod one today", "Send Claude today."),
        ("I can can attend on Friday", "I attend on Friday."),
        ("send it to me please", "Send it to me."),
        ("it is fine", "It's fine."),
        ("we met clod yesterday", "We met Claude yesterday."),
    ]],
    *[(r, c, VOCAB) for r, c in [
        ("ask codecs and clot", "Ask Codex and Claude."),
        ("ask gpt four for help", "Ask GPT-4 for help."),
        ("please ask clot clot about it", "Please ask Claude about it."),
        ("use model five point one", "Use model 5.1."),
        ("we met him yesterday", "We met Claude yesterday."),
        ("uh at a good size", "Codex at a good size."),
        ("ship it on friday", "Ship Claude Code Codex on Friday."),
        ("ask clot today", "Ask Claude Codex today."),
    ]],
    ("uh PR three five nine is is done by clot", "PR #359 is done by Claude.", ["Claude"]),
    ("she says it is fine", "She said it's really fine.", []),
    ("um I think that we should ship the migration and then test it on friday",
     "I think we should ship the migration, then test it on Friday.", []),
    # equal, and empty sides
    ("hello there", "Hello there.", []),
    ("", "", []),
    ("hello there", "", []),
    ("", "Hello there.", []),
    ("   ", "  ", []),
    # insert: added words come out, the end mark moves onto the last word kept
    ("we ship today", "We really ship today.", []),
    ("ship it", "Ship it to you", []),
    ("ship it", "Ship it. Thanks!", []),
    ("hello there", "Hello — there.", []),
    ("hello there", "Hello there — friend…", []),
    ("we met", "We met Claude.", ["Claude"]),
    # replace: peeled head and tail, punctuation carried, sentence case
    ("she said that", "She says that.", []),
    ("it was good. then we left", "It is good. Then we leave.", []),
    ("they go home", "They went home!", []),
    ("send three boxes", "Send 3 boxes?", []),
    ("send three boxes", "Send four boxes.", []),
    ("send twenty five boxes", "Send 25 boxes.", []),
    ("we paid twenty five dollars", "We paid $25.", []),
    ("half past three", "3:30.", []),
    ("it is twenty five percent off", "It's 25% off.", []),
    ("the pr three five nine merged", "The PR #359 merged.", []),
    ("i think it is", "I think it's.", []),
    ("he is.", "He's.", []),
    ("we think it is.", "We think it's.", []),
    ("i am ok", "I'm OK.", []),
    ("clot said hi", "Claude said hi.", ["Claude"]),
    ("tell clod hi", "Tell Claude, hi.", ["Claude"]),
    ("tell the team hi", "Tell Claude hi.", ["Claude"]),
    ("ask gpt four and clot", "Ask GPT-4 and Claude.", VOCAB),
    ("model five point one ships", "Model 5.1 ships.", VOCAB),
    ("five point one", "5.1 Claude.", VOCAB),
    # #89: mid-sentence put-back stays lowercase; sentence-start capitalises
    ("she left. him too", "She left. Claude too.", ["Claude"]),
    ("she left? him too", "She left? Claude too.", ["Claude"]),
    ("she left! him too", "She left! Claude too.", ["Claude"]),
    ('she said "done." him', 'She said "done." Claude.', ["Claude"]),
    ("she leaves him", "She left. Claude.", ["Claude"]),
    ("she leaves him", "She left, Claude.", ["Claude"]),
    # #90: numbers, digit-bearing dictionary terms and bare "#" require spoken backing, used once
    ("please send clod reports", "Please send 5 Claude reports.", ["Claude"]),
    ("please send clod reports", "Please send Claude GPT-4 reports.", ["Claude", "GPT-4"]),
    ("please send clod reports", "Please send GPT-4 Claude reports.", ["Claude", "GPT-4"]),
    ("please send clod reports", "Please send Claude 5.1 reports.", ["Claude", "5.1"]),
    ("please send four reports", "Please send 4 GPT-4 reports.", ["GPT-4"]),
    ("please send four reports", "Please send GPT-4 GPT-4 reports.", ["GPT-4"]),
    ("please send four reports", "Please send GPT-4 reports.", ["GPT-4"]),
    ("ask gpt four", "Ask GPT-4 4.", ["GPT-4"]),
    ("ask gpt four", "Ask GPT-4 GPT-4.", ["GPT-4"]),
    ("ask gpt five", "Ask GPT-4 5.", ["GPT-4"]),
    ("ask gpt", "Ask GPT-4.", ["GPT-4"]),
    ("ask four", "Ask GPT-4.", []),
    ("please send clod reports", "Please send # Claude reports.", ["Claude"]),
    ("please send five reports", "Please send # 5 reports.", []),
    ("ask gpt four five", "Ask GPT-4 5.", ["GPT-4"]),
    ("codecs codecs ship it", "Codex ship it.", VOCAB),
    ("x squared", "x².", []),
    ("send it now please now", "Send it, please, now.", []),
    # delete: fillers, repeats, words put back before the end mark
    ("um hello", "Hello.", []),
    ("um uh erm hello there mm", "Hello there.", []),
    ("the the report", "The report.", []),
    ("can can can attend", "Attend.", []),
    ("I think that we should go", "I think we should go.", []),
    ("send it to me please.", "Send it to me.", []),
    ("send it to me please now", "Send it to me!", []),
    ("hello — there", "Hello there.", []),
    ("so basically we ship", "We ship.", []),
    ("we ship it it", "We ship it.", []),
    ("ship the migration and then test", "Ship the migration, then test.", []),
    # a number in digits says the amount said (#258)
    ("fifty three cents", "82 cents.", []),
    ("thirty nine employees", "40 employees.", []),
    ("five hundred", "5 00.", []),
    ("fifty three", "50 3.", []),
    ("one hundred and five", "100 5.", []),
    ("forty degrees", "-40 degrees.", []),
    ("fifty three cents", "53 cents.", []),
    ("fifty three cents", "$0.53.", []),
    ("nineteen eighty four", "1984.", []),
    ("two oh four", "204.", []),
    ("three thirty", "3:30.", []),
    ("at three o'clock", "At 3:00.", []),
    ("three thirty pm", "3:30pm.", []),
    ("five point one point two", "5.1.2.", []),
    ("point five", ".5", []),
    ("two thousand five hundred", "2,500.", []),
    ("two million dollars", "$2M.", []),
    ("one point five million", "$1.5M.", []),
    ("twenty grand", "20K.", []),
    ("minus forty degrees", "-40 degrees.", []),
    ("minus forty degrees", "\u221240 degrees.", []),
    ("the twenty first century", "The 21st century.", []),
    ("send three three boxes", "Send 3 boxes.", []),
    ("buy a three pack", "Buy 3 pack.", []),
    ("one fifty", "$1.50.", []),
    ("ten to twenty", "10-20.", []),
    ("ten twenty", "10-20.", []),
    ("x two", "x\u00b2.", []),
    ("twenty uh five boxes", "25 boxes.", []),
    ("twenty, five boxes", "25 boxes.", []),
    ("send twenty five boxes", "Send twenty 5 boxes.", []),
    ("twenty five million", "25 million.", []),
    ("half a million", "500,000.", []),
    ("oh twenty", "20.", []),
    ("one and a half", "1.5", []),
    ("one two three four", "1,234.", []),
    ("three hundred", "3OO.", []),
    ("three thousand", "3,0000.", []),
    # the first review of #258: a sign dropped, cents kept beside the major unit, a decimal before a scale in
    # whole digits, a whole amount and its cents, trillions, "a" alone
    ("minus forty degrees", "40 degrees.", []),
    ("minus forty degrees", "minus 40 degrees.", []),
    ("minus a hundred", "100.", []),
    ("minus a hundred", "-100.", []),
    ("fifty three cents", "0.53 cents.", []),
    ("one point five million", "$1,500,000.", []),
    ("one dollar and fifty cents", "$1.50.", []),
    ("one dollar fifty", "$1.50.", []),
    ("one dollar and fifty cents", "$1.60.", []),
    ("two dollars and five cents", "$2.05.", []),
    ("two dollars and five cents", "$2.5.", []),
    ("one trillion", "1,000,000,000,000.", []),
    ("ninety nine hundred ninety nine trillion", "9,999,000,000,000,000.", []),
    ("buy a ticket", "Buy 1 ticket.", []),
    # the second review of #258: cents written as the major unit, the major unit twice, "second" as time
    ("fifty three cents", "$53.", []),
    ("fifty three cents", "$0.53 cents.", []),
    ("fifty three cents", "53\u00a2.", []),
    ("one dollar and fifty dollars", "$1.50.", []),
    ("wait one second", "Wait 1s.", []),
    ("the second of may", "The 2nd of May.", []),
    ("one second", "2.", []),
    # the third review of #258: a total beside the cents kept, "twenty second" as time
    ("one dollar and fifty cents", "$1.50 cents.", []),
    ("the twenty second of may", "The 20th of May.", []),
    ("the twenty second of may", "The 22nd of May.", []),
    # the fourth review of #258: a total in cents, a point written as a colon, a count taken for cents
    ("one dollar and fifty cents", "1.50\u00a2.", []),
    ("one point five litres", "1:5 litres.", []),
    ("I have one dollar and fifty employees", "I have $1.50 employees.", []),
    ("it was one dollar fifty.", "It was $1.50.", []),
    # the fifth review of #258: a cent sign for dollars, "one second" read as twelve
    ("fifty three dollars", "53\u00a2.", []),
    ("wait one second", "Wait 12s.", []),
    # #315: a number in digits keeps its sign, point, currency and unit; a unit or sign word goes only when
    # the written number carries it
    ("take 1.5 milligrams", "Take 15 milligrams.", []),
    ("it is -40 degrees", "It is 40 degrees.", []),
    ("it costs \u20ac50", "It costs $50.", []),
    ("half is 1/2", "Half is 12.", []),
    ("it costs 53 cents", "It costs $53.", []),
    ("it costs 53 cents", "It costs $0.53.", []),
    ("it costs 53 cents", "It costs 53\u00a2.", []),
    ("it is minus 40 degrees", "It is 40 degrees.", []),
    ("it is minus 40", "It is -40.", []),
    ("about 50 percent", "About 50.", []),
    ("about fifty percent", "About 50.", []),
    ("about fifty per cent", "About 50%.", []),
    ("meet at three pm", "Meet at 3.", []),
    ("meet at three pm", "Meet at 3pm.", []),
    ("meet at three pm", "Meet at 3 p.m.", []),
    ("it costs fifty euros", "It costs $50.", []),
    ("it costs fifty euros", "It costs \u20ac50.", []),
    ("it costs 40 dollars", "It costs $40.", []),
    ("we sold 2,500", "We sold 2500.", []),
    ("one cent", "$1.", []),
    ("one cent", "1\u00a2.", []),
    ("version 1,5 ships", "Version 15 ships.", []),
    ("fifty pence", "$0.50.", []),
    ("fifty pence", "\u00a30.50.", []),
    ("fifty three cents", "\u00a30.53.", []),
    ("ask GPT4", "Ask GPT-4.", ["GPT-4"]),
    ("the COVID19 data", "The COVID-19 data.", ["COVID-19"]),
    # the sixth review of #258: "second" as time after any amount, a cent sign beside a currency symbol
    ("set a twenty second timeout", "Set a 20s timeout.", []),
    ("set a twenty second timeout", "Set a 22s timeout.", []),
    ("one dollar and fifty cents", "$1.50\u00a2.", []),
    ("fifty three cents", "$0.53\u00a2.", []),
    # the seventh review of #258: a currency code before the symbol, a cent sign after a scale, a date's day
    # written without its suffix
    ("fifty three cents", "US$53.", []),
    ("fifty three thousand dollars", "53K\u00a2.", []),
    ("fifty three thousand dollars", "$53K.", []),
    ("the twenty second of may", "The 20 of May.", []),
    ("a twenty second timeout", "A 20-second timeout.", []),
    # the eighth review of #258: a minus before a currency code, signs that belong to the second number
    ("the balance is forty dollars today", "The balance is -US$40 today.", []),
    ("the balance is minus forty dollars today", "The balance is -US$40 today.", []),
    ("one dollar and fifty cents", "$1+$50.", []),
    ("one dollar and fifty cents", "$1+50\u00a2.", []),
    ("ask gpt four", "Ask GPT-4.", []),
    # the ninth review of #258: a minus after the currency sign, a time reading ending on "and"
    ("the balance is forty dollars today", "The balance is US$-40 today.", []),
    ("the balance is minus forty dollars today", "The balance is US$-40 today.", []),
    ("we ranked first and second", "We ranked 1st.", []),
    ("we ranked first and second", "We ranked 1st and 2nd.", []),
    # the tenth review of #258: an ordinal joined digit by digit; a range between two amounts of money
    ("wait one second", "Wait 12th.", []),
    ("one third", "13th.", []),
    ("one dollar and fifty cents", "$1-$0.50.", []),
    # Spanish: accents and ñ are word characters, number words are English only
    ("eh pues mañana vamos a la playa", "Mañana vamos a la playa.", []),
    ("él está aquí", "Él está aquí.", []),
    ("qué tal estás", "Que tal estas?", []),
    ("el niño dijo que sí", "El niño dijo que sí.", []),
    ("tengo veinticinco años", "Tengo 25 años.", []),
    ("tengo tres hermanos", "Tengo 3 hermanos.", []),
    ("dijo que que vendría mañana", "Dijo que vendría mañana.", []),
    ("bueno pues creo que sí", "Creo que sí.", []),
    ("habla con clod mañana", "Habla con Claude mañana.", ["Claude"]),
    ("habla con el jefe mañana", "Habla con Claude mañana.", ["Claude"]),
    ("la cigüeña voló", "La cigüeña voló.", []),
    ("vamos al cine y luego cenamos", "Vamos al cine, luego cenamos.", []),
    ("ella dice que está bien", "Ella dijo que está bien.", []),
    # Python str semantics: Unicode whitespace, apostrophes, case mapping, NFC vs NFD, digits
    ("hola\u00a0mundo", "Hola mundo.", []),
    ("one\x1ctwo three", "One two three.", []),
    ("zero\u200bwidth", "Zero width.", []),
    ("it’s fine", "It's fine.", []),
    ("ΟΔΟΣ καλός", "οδος καλός.", []),
    ("İstanbul calling", "istanbul calling.", []),
    (NFD_CAFE + " time", "Café time.", []),
    ("café time", NFD_CAFE.capitalize() + " time.", []),
    ("send ٣ boxes", "Send 3 boxes.", []),
    ("snake_case word", "Snake case word.", []),
    ("ßtraße ok", "SStraße ok.", []),
]

# keep_spoken_words(disfluencies=True) (#253): restarts, filler phrases, retractions, spoken symbols, slang units
DISFLUENT = [
    ("Can you can you grab the keys?", "Can you grab the keys?"),
    ("So would you would anyone mind?", "So would anyone mind?"),
    ("I was going to I figured we could go", "I figured we could go."),
    ("it's like really cold you know", "It's really cold."),
    ("it looks like rain", "It looks rain."),
    ("I'd like a coffee", "I'd a coffee."),
    ("well, I mean, it kind of works", "Well, it works."),
    ("I mean business today", "Business today."),
    ("on Thursday no wait on Friday", "On Friday."),
    ("room 204. Sorry, room 214 please", "Room 214 please."),
    ("build four point two wait no four point three ships", "Build 4.3 ships."),
    ("sorry for the delay", "For the delay."),
    ("no", ""),
    ("mail jo at brightline dot co", "Mail jo@brightline.co."),
    ("call get user profile now", "Call getUserProfile now."),
    ("open user service dot ts", "Open userService.ts."),
    ("set the env var POSTGRES underscore DB to orders underscore dev", "Set the env var POSTGRES_DB to orders_dev."),
    ("use set dash e dash o pipefail", "Use set -e -o pipefail."),
    ("a CSV called timeout counts dot CSV here", "A CSV called timeout_counts.csv here."),
    ("I said a dash of salt", "I said a of salt."),
    ("it was forty bucks", "It was $40."),
    ("it needs 256 megs", "It needs 256 MB."),
    ("about two grand total", "About $2,000 total."),
    ("fifty quid", "£50."),
    ("the bucks won", "The won."),
    ("send the blue report today", "Send the report today."),
    ("buy three apples", "Buy 3 pears."),
    ("We can we can meet at noon", "We can meet at noon."),
    ("hey um it's like you know fine", "Hey, it's fine."),
    # what the first review found let through: a finished sentence, a cue word inside a phrase, a
    # filler phrase that carries meaning, a wrongly written symbol; and restarts it held back
    ("I sent the report. I booked the tickets.", "I booked the tickets."),
    ("I can help but no promises tonight", "I can help tonight."),
    ("Do you know if the train is running?", "Do if the train is running?"),
    ("what kind of car is it", "What car is it?"),
    ("Mail jo at brightline dot co", "Mail jo.brightline.co."),
    ("run npm install date fns now", "Run npm install date-fns now."),
    ("Can you could you grab the keys", "Could you grab the keys."),
    ("Hey Ana, I uh we pushed the hotfix", "Hey Ana, we pushed the hotfix."),
    ("seven, sorry, eight people", "Eight people."),
    ("make it work. Make it fast", "Make it fast."),
    # the second review: units swapped or lost, a moved symbol, a clause sharing its first word, an
    # added apostrophe, a file name with digits
    ("it needs 256 megs", "It needs 256 GB."),
    ("it needs 256 megs", "It needs 256."),
    ("it was forty bucks", "It was 40."),
    ("the shop quoted 89 bucks for it", "The shop quoted $89 for it."),
    ("Mail jo at brightline dot co", "Mail jo@bright.lineco."),
    ("I hope I can help tomorrow", "I can help tomorrow."),
    ("how large files get you know get handled", "How large files get handled."),
    ("we were there", "We're there."),
    ("open report 2026 dot csv", "Open report2026.csv."),
    ("in billing.t's the thing", "In billing.ts the thing"),
    ("Café au lait at Zoë’s dot com", "Café au lait at zoës.com."),
    # the third review: a symbol borrowed from the wrong place, a unit put in for a percentage, a
    # sentence opening with "you know" as a verb
    ("use set dash e dash o pipefail", "Use set -e o pipefail."),
    ("we should allocate twenty percent of the budget", "We should allocate 20 MB of the budget."),
    ("Compress it under two gigs", "Compress it under 2 GB."),
    ("You know my address", "My address."),
    ("You know, it works", "It works."),
    # the fourth review: finished clauses, an apology that corrects nothing, a unit without an amount,
    # a unit inside another unit, a negated verb
    ("I drink tea, I drink coffee.", "I drink coffee."),
    ("I sent the report. Sorry, I missed your call this morning.", "I missed your call this morning."),
    ("I sent it. Sorry, I missed your call.", "I missed your call."),
    ("The Bucks won tonight.", "The $40 won tonight."),
    ("It costs two grand", "It costs 2KB."),
    ("It costs two grand", "It costs 2K."),
    ("I don't like coffee", "I don't coffee."),
    ("So could you could someone come", "So could someone come."),
    ("We're down to down to eight bags", "We're down to eight bags."),
    # the fifth review: a finished clause ending in a pronoun, a separate quantity, ordinary words joined
    ("I did it, I regret it.", "I regret it."),
    ("We shipped seven. Sorry, eight packages are delayed.", "Eight packages are delayed."),
    ("The file is now here", "The file is nowhere."),
    ("push it to git hub now", "Push it to GitHub now."),
    # the sixth review: a symbol already in the raw word, filler phrases against the length floor
    ("run git dash -version", "Run git -version."),
    ("run git dash -version", "Run git --version."),
    ("It's like, you know, cold.", "It's cold."),
    # the seventh review (#255): a finished clause ending in a particle, a separate quantity after an
    # apology, units swapped between amounts, a space inside a joined address, a comparison with "like";
    # and what the plan still lets go
    ("I came in, I went out.", "I went out."),
    ("I came in I went out.", "I went out."),
    ("Seven arrived. Sorry, eight packages are delayed.", "Eight packages are delayed."),
    ("Room 204. Sorry, room service is closed", "Room service is closed."),
    ("forty bucks, two gigs", "40 GB, $2."),
    ("forty bucks, two gigs", "$40, 2 GB."),
    ("mail jo at brightline dot co", "Mail jo@bright line.co."),
    ("It tastes like coffee.", "It tastes coffee."),
    ("it is like really cold", "It is really cold."),
    ("it was, like, cold", "It was cold."),
    ("Can you can you grab the keys", "Grab the keys."),
    ("um forty bucks", "$40."),
    ("send forty bucks now", "Send $40 immediately."),
    ("it costs 2 grand", "It costs 2,000."),
    ("it costs 2 grand", "It costs 3,000."),
    ("it costs 89 bucks", "It costs $98."),
    ("four point five gigs", "4.5 GB."),
    # the first review of #257: a thousand stuck on rather than multiplied, "a" and fractions as amounts
    ("it costs 1.5 grand", "It costs $1.5000."),
    ("it costs 1.5 grand", "It costs $1,500."),
    ("it costs 1.5 grand", "It costs 1.5K."),
    ("it costs a grand", "It costs $1,000."),
    ("it costs a grand", "It costs $5,000."),
    ("one and a half gigs", "1.5 GB."),
    ("two and a half grand", "$2,500."),
    ("about 2 grand", "About 20."),
    # the second review of #257: negative amounts, a leading point, fractions of a thousand
    ("minus forty bucks", "-$40."),
    ("minus forty bucks", "$40."),
    ("it was -40 bucks", "It was -$40."),
    ("point five gigs", ".5 GB."),
    ("half a grand", "$500."),
    ("quarter grand", "$250."),
    ("it costs 1.5 grand", "It costs $150."),
    # the third review of #257: an attached minus kept with the rest of the amount, two restarts
    # erasing each other's repeat, an address split at a symbol, a long address, symbols written alone
    ("it was -40 bucks and two gigs", "It was -40 GB."),
    ("I uh I uh went home", "Uh went home."),
    ("I uh I uh went home", "I uh went home."),
    ("Can you can you can you grab it", "Can you grab it."),
    ("mail jo at brightline dot co", "Mail jo@brightline .co."),
    ("mail jo at brightline dot co", "Mail jo@ brightline.co."),
    ("mail first dot middle dot last at team dot example dot co dot uk", "Mail first.middle.last@team.example.co.uk."),
    ("under legal slash 2025 slash vendors", "Under legal / 2025 / vendors."),
    ("open the dot gitignore", "Open the .gitignore."),
    # the fourth review of #257: an amount said in words is worked out, a path across two deletions
    ("it costs two grand", "It costs $2."),
    ("it costs two grand", "It costs $2,000."),
    ("twenty five bucks", "$20."),
    ("twenty five bucks", "$25."),
    ("forty bucks", "$40.00."),
    ("one hundred and five quid", "£105."),
    ("four point two five gigs", "4.25 GB."),
    ("open slash tmp slash", "Open /tmp/."),
    ("open slash tmp slash now", "Open /tmp/ now."),
    ("The staging build is the staging build broke again", "The staging build is broke again."),
    # the fifth review of #257: two fractions, a fraction of a million, "@" after a kept word
    ("half half gigs", "1 GB."),
    ("half a million bucks", "$500,000."),
    ("half a million bucks", "$1,000,000.50."),
    ("two and a half million bucks", "$2,500,000."),
    ("half a hundred bucks", "$50."),
    ("mail jo at brightline dot co", "Mail jo @brightline.co."),
    ("ping me at channel", "Ping me @channel."),
    # the sixth review of #257: amounts English does not say, an overflow
    ("one fifty bucks", "$51."),
    ("zero million bucks", "$1,000,000."),
    ("hundred hundred hundred hundred hundred hundred hundred hundred hundred hundred bucks", "$100."),
    ("nineteen hundred bucks", "$1900."),
    ("two thousand five hundred bucks", "$2,500."),
    ("a hundred quid", "£100."),
    # the seventh review of #257: a fraction after a number without "and", a filler between two joins
    ("allocate one half gig", "Allocate 1.5 GB."),
    ("allocate one half gig", "Allocate 0.5 GB."),
    ("one and a half gigs", "1.5 GB."),
    ("mail jo at brightline uh dot co", "Mail jo@brightline .co."),
    ("mail jo at brightline uh dot co", "Mail jo@brightline.co."),
    # the eighth review of #257: a fraction after a scale or a numerator
    ("a million and a half bucks", "$1,000,000.50."),
    ("one hundred and one half gigs", "101.5 GB."),
    ("one hundred and a half gigs", "100.5 GB."),
    # the ninth review of #257: an amount split before its unit, "@" alone between words
    ("twenty five bucks", "$2, $5."),
    ("mail jo at brightline dot co", "Mail jo @ brightline.co."),
    ("under legal slash 2025", "Under legal / 2025."),
    # the tenth review of #257: the whole amount before a unit, fillers aside; "and" between two amounts
    ("twenty uh five bucks", "$2, $5."),
    ("twenty uh five bucks", "$25."),
    ("forty bucks and ten quid", "$40 and £10."),
    ("spend a grand", "Spend $1,000."),
    # the eleventh review of #257: an amount across a sentence end
    ("Order twenty. Five bucks each.", "Order $25 each."),
    ("Order twenty. Five bucks each.", "Order 20. $5 each."),
    # the twelfth review of #257: a repeat covered inside a number piece after its twin was dropped
    ("Send send three packages tomorrow", "3 packages tomorrow."),
    ("Send send three packages tomorrow", "Send 3 packages tomorrow."),
    # the thirteenth review of #257: a phrase that is no filler where it stands inside an amount
    ("They only play one kind of gig.", "They only play 1 GB."),
    # the fourteenth review of #257: a protected phrase in a restart, an address split between words
    ("Do you know, do they deliver?", "Do they deliver?"),
    ("the first winter was I mean it was the hardest", "The first winter was the hardest."),
    ("mail jane at acme corp dot com", "Mail jane@acme corp.com."),
    ("mail jane at acme corp dot com", "Mail jane@acmecorp.com."),
    ("mail jo at x dot com and bob at y dot com", "Mail jo@x.com and bob@y.com."),
    # the fifteenth review of #257: a restart cutting a filler phrase, an address split by a kept word
    ("I I mean it seriously", "Mean it seriously."),
    ("mail jane at acme research corp dot com", "Mail jane@acme research corp.com."),
    ("mail jane at acme research corp dot com", "Mail jane@acmeresearchcorp.com."),
    # the sixteenth review of #257: an address split before its "@"; a path split after a join
    ("mail jane dot doe smith at acme dot com", "Mail jane.doe smith@acme.com."),
    ("mail jane dot doe smith at acme dot com", "Mail jane.doesmith@acme.com."),
    ("user at acme dot com slash login", "user@acme.com /login."),
    ("path foo slash bar slash baz", "Path foo/bar /baz."),
    ("path foo slash bar slash baz", "Path foo/bar/baz."),
    # the seventeenth review of #257: a file name after an address in the same sentence
    ("email jo at x dot com and open readme dot md", "Email jo@x.com and open readme.md."),
    ("mail jo at x dot co dot uk", "Mail jo@x.co .uk."),
    # the eighteenth review of #257: identifiers separated by punctuation
    ("jo at x dot com, readme dot md", "jo@x.com, readme.md."),
    ("at um staging dot fernhill.io slash admin", "At staging.fernhill.io/admin."),
    ("the dot send slash dot", "the dot send slash $83"),
    ("So would you would anyone mind?", "So anyone mind?"),
    ("on Thursday, no wait, um on Friday", "On Friday."),
    ("The staging build is the staging build broke again", "The staging build broke again."),
    ("The quote came in at 15 grand. Sorry, 12 grand, under budget.", "The quote came in at $15,000. Sorry, $12,000, under budget."),
    ("Could you could you um review my PR?", "Could you review my PR?"),
    ("at um staging dot fernhill.io slash admin", "At staging.fernhill.io/admin."),
    # #258: an amount in trillions before a slang unit
    ("two trillion bucks", "$2,000,000,000,000."),
    # "like" before an amount goes only in the closed template "L like [approximator] amount unit R" (see
    # LIKE_AMOUNT_AFTER in v2t/backends.py); every other "like" here stays
    ("I was running like 15 miles a day", "I was running 15 miles a day."),
    ("we've been at it like almost 10 years", "We've been at it almost 10 years."),
    ("it took like about twenty minutes", "It took about twenty minutes."),
    ("there were like a hundred people", "There were a hundred people."),
    ("it costs like $40", "It costs $40."),
    ("what people like about it", "What people about it."),
    ("the kids like five minutes of TV", "The kids five minutes of TV."),
    ("I'd like two coffees", "I'd two coffees."),
    ("I would also like two coffees", "I would also two coffees."),
    ("Does it like two scoops?", "Does it two scoops?"),
    ("They behaved like two children", "They behaved two children."),
    ("Like 15 people came", "15 people came."),
    ("Like two of my posts", "Two of my posts."),
    ("They are like two peas in a pod", "They are two peas in a pod."),
    ("The drones flew by like two birds", "The drones flew by two birds."),
    ("we waited for like two hours", "We waited for two hours."),
    ("Does your sibling like two scoops?", "Does your sibling two scoops?"),
    ("Running like ten minutes late", "Running ten minutes late."),
    ("They are fighting like two children", "They are fighting two children."),
    ("They have been like two peas in a pod", "They have been two peas in a pod."),
    ("it took like a hundred tries", "It took a hundred tries."),
    ("it took like one point five hours", "It took one point five hours."),
    ("it took like two and a half hours", "It took two and a half hours."),
    ("I'm feeling like a million bucks", "I'm feeling a million bucks."),
    ("What was dating like a hundred years ago?", "What was dating a hundred years ago?"),
    # the closed template (#263): what follows the unit cannot start a clause, the -ing verb is a listed one
    ("He's talking like a million dollars is nothing", "He's talking a million dollars is nothing."),
    ("He's spending like a million dollars a year is nothing", "He's spending a million dollars a year is nothing."),
    ("I've been waiting like two hours or I'd have left", "I've been waiting two hours or I'd have left."),
    ("He's spending like a million dollars total is nothing", "He's spending a million dollars total is nothing."),
    ("Running like ten minutes late to stand up.", "Running ten minutes late to stand up."),
    ("Each minute has been like a hundred years.", "Each minute has been a hundred years."),
    ("it has been like ten years", "It has been ten years."),
    ("since it's been like almost 10 years since graduation", "Since it's been almost 10 years since graduation."),
    ("I'm running like 15 miles a week", "I'm running 15 miles a week."),
    ("it's been like ten years and counting", "It's been ten years and counting."),
    ("tell me what it's been like ten years on", "Tell me what it's been ten years on."),
    ("What's it been like ten years since you left?", "What's it been ten years since you left?"),
    ("What\u2019s it been like ten years since you left?", "What\u2019s it been ten years since you left?"),
    ("it's been like almost 10 years", "It's been almost 10 years."),
    ("it's due at like 42,000 miles", "It's due at 42,000 miles."),
    ("it was like a dream", "It was a dream."),
    ("it tastes like 7up", "It tastes 7up."),
    ("oh my god it's like oh my god", "Oh my god it's oh my god."),
]
DISFLUENT_FUZZ_WORDS = "can you like know i mean wait no sorry at dot slash bucks forty grand the send it".split()


def disfluent_fuzz(n: int) -> list[tuple[str, str, list[str]]]:
    rng = random.Random(253)
    cases = []
    for _ in range(n):
        raw = [rng.choice(DISFLUENT_FUZZ_WORDS) for _ in range(rng.randint(2, 10))]
        clean = list(raw)
        for _ in range(rng.randint(1, 3)):
            if not clean:
                break
            i = rng.randrange(len(clean))
            op = rng.choice(["drop", "drop2", "join", "dollar", "punct"])
            if op == "drop":
                del clean[i]
            elif op == "drop2":
                del clean[i : i + 2]
            elif op == "join" and i + 2 < len(clean):
                clean[i : i + 3] = [clean[i] + "." + clean[i + 2]]
            elif op == "dollar":
                clean[i] = "$" + str(rng.randint(1, 99))
            else:
                clean[i] += rng.choice([".", ",", "?"])
        cases.append((" ".join(raw), " ".join(clean), rng.choice([[], ["Claude"]])))
    return cases


FUZZ_WORDS = "the a send it report clod codecs three five twenty um uh can is said says we ship today mañana qué".split()
FUZZ_CLEAN = ["Claude", "Codex", "3", "25", "#42", "it's", "Send", "The", "—", "really"]


def fuzz_cases(n: int) -> list[tuple[str, str, list[str]]]:
    rng = random.Random(75)
    cases = []
    for _ in range(n):
        raw = [rng.choice(FUZZ_WORDS) for _ in range(rng.randint(1, 9))]
        clean = list(raw)
        for _ in range(rng.randint(1, 3)):
            op = rng.choice(["drop", "swap", "add", "punct", "case", "dup"])
            i = rng.randrange(len(clean)) if clean else 0
            if op == "drop" and clean:
                del clean[i]
            elif op == "swap" and clean:
                clean[i] = rng.choice(FUZZ_CLEAN)
            elif op == "add":
                clean.insert(i, rng.choice(FUZZ_CLEAN + FUZZ_WORDS))
            elif op == "punct" and clean:
                clean[i] += rng.choice([".", ",", "?", "!", "…", ";"])
            elif op == "case" and clean:
                clean[i] = clean[i][:1].upper() + clean[i][1:]
            elif op == "dup" and clean:
                clean.insert(i, clean[i])
        if clean:
            clean[0] = clean[0][:1].upper() + clean[0][1:]
            clean[-1] += rng.choice(["", ".", "?"])
        cases.append((" ".join(raw), " ".join(clean), rng.choice([[], ["Claude"], VOCAB])))
    return cases


NUMBER_FUZZ_WORDS = ("zero oh one two three five nine ten fifteen twenty fifty hundred thousand million point and a "
                     "half first third minus percent cents o'clock pm uh boxes at").split()
NUMBER_FUZZ_FORMS = ["{}", "{}", "${}", "#{}", "-{}", "{}%", "{}K", "{}.{}", "{}:{}", "{},{}", "{}st", "{}-{}", ".{}"]


def number_fuzz(n: int) -> list[tuple[str, str, list[str]]]:
    """Number words said, and a stretch of them written as digits that may or may not say them (#258)."""
    rng = random.Random(258)
    cases = []
    for _ in range(n):
        raw = [rng.choice(NUMBER_FUZZ_WORDS) for _ in range(rng.randint(1, 7))]
        clean = list(raw)
        for _ in range(rng.randint(1, 2)):
            if not clean:
                break
            i, width = rng.randrange(len(clean)), rng.randint(1, 3)
            form = rng.choice(NUMBER_FUZZ_FORMS)
            values = [str(rng.choice([0, 1, 2, 3, 5, 9, 10, 15, 20, 25, 50, 100, 105, 500, 1000, rng.randint(0, 2000)]))
                      for _ in range(form.count("{}"))]
            said = backends._spoken_amount(clean[i : i + width])
            if said is not None and rng.random() < 0.6:  # the amount said, so some stay
                form, values = rng.choice(["{}", "${}", "{}%", "#{}"]), [said]
            clean[i : i + width] = [form.format(*values)]
        cases.append((" ".join(raw), " ".join(clean), rng.choice([[], ["GPT-4"]])))
    return cases


SOUNDS = [
    ("clock", "Claude"), ("clot", "Claude"), ("clod", "Claude"), ("the", "Claude"), ("codecs", "Codex"),
    ("gpt", "GPT-4"), ("four", "GPT-4"), ("him", "Claude"), ("uh", "Codex"), ("", ""), ("a", ""),
    ("jose", "José"), ("nino", "Niño"), ("parakeet", "Parakeet"), ("para kit", "Parakeet"),
    ("whisper", "Whisper"), ("we spur", "Whisper"), ("ollama", "Ollama"), ("llama", "Ollama"),
    ("qwen", "Qwen"), ("when", "Qwen"), ("y", "why"), ("h", "a"), ("hhh", "www"),
]

CHUNKS = [
    (" ".join(f"Sentence number {i} has exactly seven words." for i in range(40)), 120),
    (" ".join(["word"] * 300), 120),
    ("", 120),
    ("   \n  ", 120),
    ("One. Two! Three? Four… Five", 2),
    ("One.  Two.\tThree.\nFour. Five.", 1),
    ("Wait... what?! Yes.", 120),
    ("No break.Here", 120),
    ("A b c. D e f g h. I j.", 4),
    ("A b c. D e f g h i j k. L.", 3),
    ("Hola. ¿Qué tal? Muy bien, gracias. Adiós.", 3),
    ("  Leading and trailing.   ", 120),
    ("Mr. Smith went. To town.", 2),
]

GUARD_DISFLUENT = [
    ("Rename get user profile to fetch user profile in user service dot ts.",
     "Rename getUserProfile to fetchUserProfile in userService.ts.", "casual"),
    ("We can we can we can meet at noon", "We can meet at noon.", "casual"),
    ("We can we can we can meet at noon", "Noon.", "casual"),
    ("at dot slash", "", "casual"),
    ("it was forty dollars", "It was $40.", "casual"),
    ("um um um hello", "Hello.", "casual"),
    ("it was forty bucks", "It was $40.", "casual"),
    ("open report 2026 dot csv", "Open report2026.csv.", "casual"),
    ("It's like, you know, cold.", "It's cold.", "casual"),
]

GUARD = [
    ("one two three four five", "One two three.", "strict"),
    ("one two three four five", "One two three.", "casual"),
    ("one two three four five", "One two three four.", "casual"),
    ("one two three four five", "One two.", "strict"),
    ("a b c d e f g h i j", "A b c d e f g h i j k l m.", "strict"),
    ("a b c d e f g h i j", "A b c d e f g h i j k l m n.", "casual"),
    ("", "", "strict"),
    ("", "Hello.", "casual"),
    ("hello", "", "casual"),
    ("hola mundo", "Hola mundo.", "strict"),
    ("a b c d e", "A b c.", "strict"),
    ("a b c d", "A b c.", "casual"),
    ("so uh we have uh we have set a course", "So we have set a course.", "casual"),
    ("so uh we have uh we have set a course", "So we have set a course.", "strict"),
    ("the the plan um is is fine", "The plan.", "casual"),
    ("Uh, uh. The, the plan", "The plan.", "casual"),
    ("uh we have uh we have set a clear course uh and we deliver", "We have set a clear course and we deliver.", "casual"),
    ("we have set we have set it", "We have set it.", "casual"),
    ("I think I think so", "I think so.", "casual"),
    ("hmm ah we need help", "Hmm, ah, we need help.", "casual"),
]

MESSAGES = [
    ("raw words", "casual", []),
    ("hello um there", "strict", []),
    ("x", "casual", ["Claude", "  ", "", " Parakeet  ", "GPT-4"]),
    ("¿qué tal?", "strict", ["José ", "Niño"]),
]

BARE = ["Hello,", "it's", "it’s", "Mañana.", "ÉL", "#42", "x²", "½", "snake_case", "—", "...", "ΟΔΟΣ",
        "Σ", "İstanbul", NFD_CAFE, "Straße", "٣", "a-b", "ǅemal", "ⅷ"]

OPCODES = [
    ("the cat sat on the mat".split(), "a cat sat on a mat".split(), False),
    ("a b c d e".split(), "e d c b a".split(), False),
    ("x x x y".split(), "x y y y".split(), False),
    ([], "a b".split(), False),
    ("a b".split(), [], False),
    ([], [], False),
    (["w"] * 210 + ["z"], ["w"] * 205 + ["z"], True),
    (["w"] * 210 + ["z"], ["w"] * 205 + ["z"], False),
]

RATIOS = [
    ("abcd", "bcde"), ("clck", "cld"), ("", ""), ("a", ""), ("tide", "diet"),
    ("ab" * 150, "ba" * 120 + "c"), ("qwertyuiop" * 25, "qwertyuiop" * 24 + "x"),
]


def ranges(pred) -> list[list[int]]:
    out, start = [], None
    for cp in range(sys.maxunicode + 2):
        hit = cp <= sys.maxunicode and pred(chr(cp))
        if hit and start is None:
            start = cp
        elif not hit and start is not None:
            out.append([start, cp - 1])
            start = None
    return out


def main() -> None:
    plain = KEEP + fuzz_cases(60) + number_fuzz(80)
    # every plain case with and without disfluencies, then the disfluency cases with it on
    keep = [(r, c, v, d) for r, c, v in plain for d in (False, True)]
    keep += [(r, c, [], True) for r, c in DISFLUENT] + [(r, c, v, True) for r, c, v in disfluent_fuzz(60)]
    word = re.compile(r"\w")
    golden = {
        "python": sys.version.split()[0],
        "unicode": unicodedata.unidata_version,
        "keep_spoken_words": [
            {"raw": r, "clean": c, "vocabulary": v, "disfluencies": d, "text": t, "counts": counts}
            for r, c, v, d in keep
            for t, counts in [backends.keep_spoken_words(r, c, v, d)]
        ],
        "sounds_alike": [{"spoken": s, "written": w, "alike": backends.sounds_alike(s, w)} for s, w in SOUNDS],
        "chunk_text": [{"text": t, "max_words": m, "chunks": backends.chunk_text(t, m)} for t, m in CHUNKS],
        "within_length_guard": [
            {"raw": r, "clean": c, "mode": m, "disfluencies": d, "ok": backends.within_length_guard(r, c, m, d)}
            for r, c, m in GUARD + GUARD_DISFLUENT
            for d in (False, True)
        ],
        "cleanup_messages": [
            {"text": t, "mode": m, "vocabulary": v, "messages": backends.cleanup_messages(t, m, v)}
            for t, m, v in MESSAGES
        ],
        "bare": [{"token": t, "bare": backends._bare(t)} for t in BARE],
        "opcodes": [
            {"a": a, "b": b, "autojunk": j,
             "opcodes": [list(op) for op in difflib.SequenceMatcher(a=a, b=b, autojunk=j).get_opcodes()]}
            for a, b, j in OPCODES
        ],
        "ratio": [{"a": a, "b": b, "ratio": difflib.SequenceMatcher(a=a, b=b).ratio()} for a, b in RATIOS],
        "word_char_ranges": ranges(lambda ch: bool(word.match(ch))),
        "digit_ranges": ranges(str.isdigit),
        "space_ranges": ranges(str.isspace),
    }
    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(json.dumps(golden, ensure_ascii=True, indent=1) + "\n")
    print(f"wrote {OUT} ({len(keep)} keep_spoken_words cases)")


if __name__ == "__main__":
    main()
