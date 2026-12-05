# o/r#7: Fix rounding in totals

## Jobs

- fix_ci
- fix_review_comments

Model: sonnet

## Description

Rounds once, at the end.

## Conversation

### octo (comment) at 2026-12-02T09:00:00Z

Per line drifts by a cent.

### maria (comment) at 2026-12-02T10:00:00Z

Why not round per line?

### maria (review) at 2026-12-02T11:00:00Z

Please add a test.

### maria (inline) at 2026-12-02T11:00:00Z

Name this helper.

## Earlier agent notes

### agent-bot (comment) at 2026-12-02T12:00:00Z

<!-- autopilot:note result=done -->
Added the helper; the unit job is still red.

## Changed files

- src/billing/total.ts (+12 -3)
- src/billing/total.test.ts (+20 -0)

## Failing CI

Failing checks: unit

Last 200 lines of the failed log:

````text
log line 51
log line 52
log line 53
log line 54
log line 55
log line 56
log line 57
log line 58
log line 59
log line 60
log line 61
log line 62
log line 63
log line 64
log line 65
log line 66
log line 67
log line 68
log line 69
log line 70
log line 71
log line 72
log line 73
log line 74
log line 75
log line 76
log line 77
log line 78
log line 79
log line 80
log line 81
log line 82
log line 83
log line 84
log line 85
log line 86
log line 87
log line 88
log line 89
log line 90
log line 91
log line 92
log line 93
log line 94
log line 95
log line 96
log line 97
log line 98
log line 99
log line 100
log line 101
log line 102
log line 103
log line 104
log line 105
log line 106
log line 107
log line 108
log line 109
log line 110
log line 111
log line 112
log line 113
log line 114
log line 115
log line 116
log line 117
log line 118
log line 119
log line 120
log line 121
log line 122
log line 123
log line 124
log line 125
log line 126
log line 127
log line 128
log line 129
log line 130
log line 131
log line 132
log line 133
log line 134
log line 135
log line 136
log line 137
log line 138
log line 139
log line 140
log line 141
log line 142
log line 143
log line 144
log line 145
log line 146
log line 147
log line 148
log line 149
log line 150
log line 151
log line 152
log line 153
log line 154
log line 155
log line 156
log line 157
log line 158
log line 159
log line 160
log line 161
log line 162
log line 163
log line 164
log line 165
log line 166
log line 167
log line 168
log line 169
log line 170
log line 171
log line 172
log line 173
log line 174
log line 175
log line 176
log line 177
log line 178
log line 179
log line 180
log line 181
log line 182
log line 183
log line 184
log line 185
log line 186
log line 187
log line 188
log line 189
log line 190
log line 191
log line 192
log line 193
log line 194
log line 195
log line 196
log line 197
log line 198
log line 199
log line 200
log line 201
log line 202
log line 203
log line 204
log line 205
log line 206
log line 207
log line 208
log line 209
log line 210
log line 211
log line 212
log line 213
log line 214
log line 215
log line 216
log line 217
log line 218
log line 219
log line 220
log line 221
log line 222
log line 223
log line 224
log line 225
log line 226
log line 227
log line 228
log line 229
log line 230
log line 231
log line 232
log line 233
log line 234
log line 235
log line 236
log line 237
log line 238
log line 239
log line 240
log line 241
log line 242
log line 243
log line 244
log line 245
log line 246
log line 247
log line 248
log line 249
log line 250
````

## Workspace

Worktree: /ws/o__r/.wt/feature-rounding

Run code only through the sandbox:

- autopilot sandbox run --item 20261204-120000/3 -- setup
- autopilot sandbox run --item 20261204-120000/3 -- test

## Knowledge

Paths are relative to the worktree. Read only what you need.

- CLAUDE.md
- README.md
