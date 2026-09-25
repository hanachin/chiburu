# frozen_string_literal: true
module Chiburu
  # RITE0400 opcode order. Each entry contains a name and operand format.
  OPCODES = [
    ["NOP", "Z"], # 0
    ["MOVE", "BB"], # 1
    ["LOADL", "BB"], # 2
    ["LOADI8", "BB"], # 3
    ["LOADINEG", "BB"], # 4
    ["LOADI__1", "B"], # 5
    ["LOADI_0", "B"], # 6
    ["LOADI_1", "B"], # 7
    ["LOADI_2", "B"], # 8
    ["LOADI_3", "B"], # 9
    ["LOADI_4", "B"], # 10
    ["LOADI_5", "B"], # 11
    ["LOADI_6", "B"], # 12
    ["LOADI_7", "B"], # 13
    ["LOADI16", "BS"], # 14
    ["LOADI32", "BSS"], # 15
    ["LOADSYM", "BB"], # 16
    ["LOADNIL", "B"], # 17
    ["LOADSELF", "B"], # 18
    ["LOADTRUE", "B"], # 19
    ["LOADFALSE", "B"], # 20
    ["GETGV", "BB"], # 21
    ["SETGV", "BB"], # 22
    ["GETSV", "BB"], # 23
    ["SETSV", "BB"], # 24
    ["GETIV", "BB"], # 25
    ["SETIV", "BB"], # 26
    ["GETCV", "BB"], # 27
    ["SETCV", "BB"], # 28
    ["GETCONST", "BB"], # 29
    ["SETCONST", "BB"], # 30
    ["GETMCNST", "BB"], # 31
    ["SETMCNST", "BB"], # 32
    ["GETUPVAR", "BBB"], # 33
    ["SETUPVAR", "BBB"], # 34
    ["GETIDX", "B"], # 35
    ["GETIDX0", "BB"], # 36
    ["SETIDX", "B"], # 37
    ["JMP", "S"], # 38
    ["JMPIF", "BS"], # 39
    ["JMPNOT", "BS"], # 40
    ["JMPNIL", "BS"], # 41
    ["JMPUW", "S"], # 42
    ["EXCEPT", "B"], # 43
    ["RESCUE", "BB"], # 44
    ["RAISEIF", "B"], # 45
    ["MATCHERR", "B"], # 46
    ["SSEND", "BBB"], # 47
    ["SSEND0", "BB"], # 48
    ["SSENDB", "BBB"], # 49
    ["SEND", "BBB"], # 50
    ["SEND0", "BB"], # 51
    ["SENDB", "BBB"], # 52
    ["CALL", "Z"], # 53
    ["BLKCALL", "BB"], # 54
    ["SUPER", "BB"], # 55
    ["ARGARY", "BS"], # 56
    ["ENTER", "W"], # 57
    ["KEY_P", "BB"], # 58
    ["KEYEND", "Z"], # 59
    ["KARG", "BB"], # 60
    ["RETURN", "B"], # 61
    ["RETURN_BLK", "B"], # 62
    ["RETSELF", "Z"], # 63
    ["RETNIL", "Z"], # 64
    ["RETTRUE", "Z"], # 65
    ["RETFALSE", "Z"], # 66
    ["BREAK", "B"], # 67
    ["BLKPUSH", "BS"], # 68
    ["ADD", "B"], # 69
    ["ADDI", "BB"], # 70
    ["SUB", "B"], # 71
    ["SUBI", "BB"], # 72
    ["ADDILV", "BBB"], # 73
    ["SUBILV", "BBB"], # 74
    ["MUL", "B"], # 75
    ["DIV", "B"], # 76
    ["EQ", "B"], # 77
    ["LT", "B"], # 78
    ["LE", "B"], # 79
    ["GT", "B"], # 80
    ["GE", "B"], # 81
    ["ARRAY", "BB"], # 82
    ["ARRAY2", "BBB"], # 83
    ["ARYCAT", "B"], # 84
    ["ARYPUSH", "BB"], # 85
    ["ARYSPLAT", "B"], # 86
    ["AREF", "BBB"], # 87
    ["ASET", "BBB"], # 88
    ["APOST", "BBB"], # 89
    ["INTERN", "B"], # 90
    ["SYMBOL", "BB"], # 91
    ["STRING", "BB"], # 92
    ["STRCAT", "B"], # 93
    ["HASH", "BB"], # 94
    ["HASHADD", "BB"], # 95
    ["HASHCAT", "B"], # 96
    ["LAMBDA", "BB"], # 97
    ["BLOCK", "BB"], # 98
    ["METHOD", "BB"], # 99
    ["RANGE_INC", "B"], # 100
    ["RANGE_EXC", "B"], # 101
    ["OCLASS", "B"], # 102
    ["CLASS", "BB"], # 103
    ["MODULE", "BB"], # 104
    ["EXEC", "BB"], # 105
    ["DEF", "BB"], # 106
    ["TDEF", "BBB"], # 107
    ["SDEF", "BBB"], # 108
    ["ALIAS", "BB"], # 109
    ["UNDEF", "B"], # 110
    ["SCLASS", "B"], # 111
    ["TCLASS", "B"], # 112
    ["DEBUG", "BBB"], # 113
    ["ERR", "B"], # 114
    ["EXT1", "Z"], # 115
    ["EXT2", "Z"], # 116
    ["EXT3", "Z"], # 117
    ["STOP", "Z"], # 118
  ].freeze
  OPERAND_LENGTHS = {"Z" => 1, "B" => 2, "BB" => 3, "BBB" => 4, "BS" => 4, "BSS" => 6, "S" => 3, "W" => 4}.freeze
  LENGTHS = OPCODES.map { |_name, operands| OPERAND_LENGTHS.fetch(operands) }.freeze
  OPCODE_FEATURES = {
    "ARYPUSH" => ["op_array", "op_arypush"],
    "INTERN" => %w[op_intern_opcode op_intern op_string],
    "SYMBOL" => ["op_pool_symbol", "op_intern", "op_string"],
    "RANGE_INC" => ["op_range"],
    "RANGE_EXC" => ["op_range"],
    "NOP" => ["op_nop"],
    "MOVE" => ["op_move"],
    "LOADL" => ["op_float"],
    "LOADI" => ["op_loadi"],
    "LOADI8" => ["op_loadi"],
    "LOADINEG" => ["op_loadineg"],
    "LOADI_0" => ["op_load_small"],
    "LOADI_1" => ["op_load_small"],
    "LOADI_2" => ["op_load_small"],
    "LOADI_3" => ["op_load_small"],
    "LOADI_4" => ["op_load_small"],
    "LOADI_5" => ["op_load_small"],
    "LOADI_6" => ["op_load_small"],
    "LOADI_7" => ["op_load_small"],
    "LOADI__1" => ["op_load_small"],
    "LOADI16" => ["op_loadi16"],
    "LOADI32" => ["op_loadi32"],
    "LOADSYM" => ["op_loadsym"],
    "LOADNIL" => ["op_special"],
    "LOADSELF" => ["op_special"],
    "LOADT" => ["op_special"],
    "LOADF" => ["op_special"],
    "LOADTRUE" => ["op_special"],
    "LOADFALSE" => ["op_special"],
    "GETGV" => ["op_globals"],
    "SETGV" => ["op_globals"],
    "SETIDX" => ["op_setidx"],
    "AREF" => ["op_assign", "op_array"],
    "APOST" => ["op_assign", "op_array"],
    "GETCV" => %w[op_class_vars op_object op_mixin op_message op_exception op_string],
    "SETCV" => %w[op_class_vars op_object op_mixin op_message op_exception op_string],
    "GETIV" => ["op_object"],
    "SETIV" => ["op_object"],
    "SETCONST" => ["op_const_store", "op_const", "op_object"],
    "SETMCNST" => ["op_const_store", "op_const", "op_object"],
    "GETCONST" => ["op_const"],
    "GETMCNST" => ["op_const", "op_object", "op_mixin"],
    "GETUPVAR" => ["op_upvar", "op_closure"],
    "SETUPVAR" => ["op_upvar", "op_closure"],
    "GETIDX" => ["op_getidx"],
    "JMP" => ["op_jmp"],
    "JMPIF" => ["op_branch"],
    "JMPNOT" => ["op_branch"],
    "JMPNIL" => ["op_branch"],
    "EXCEPT" => ["op_exception"],
    "RESCUE" => ["op_exception"],
    "RAISEIF" => ["op_exception"],
    "SSEND" => ["op_send"],
    "SSENDB" => ["op_send", "op_blkpush", "op_closure"],
    "SEND" => ["op_send"],
    "SENDB" => ["op_send", "op_blkpush", "op_closure"],
    "SUPER" => ["op_super", "op_object", "op_message", "op_exception", "op_string"],
    "ARGARY" => ["op_argary", "op_super", "op_object"],
    "ENTER" => ["op_enter"],
    "KEY_P" => ["op_keywords"],
    "KEYEND" => ["op_keywords"],
    "KARG" => ["op_keywords"],
    "RETURN" => ["op_return"],
    "RETURN_BLK" => ["op_return_blk", "op_closure", "op_return"],
    "BREAK" => ["op_break", "op_closure"],
    "BLKPUSH" => ["op_blkpush", "op_message", "op_exception", "op_string"],
    "ADD" => ["op_arith_reg"],
    "ADDI" => ["op_arith_imm"],
    "SUB" => ["op_arith_reg"],
    "SUBI" => ["op_arith_imm"],
    "MUL" => ["op_arith_reg"],
    "DIV" => ["op_arith_reg"],
    "EQ" => ["op_arith_reg"],
    "LT" => ["op_arith_reg"],
    "LE" => ["op_arith_reg"],
    "GT" => ["op_arith_reg"],
    "GE" => ["op_arith_reg"],
    "ARRAY" => ["op_array"],
    "ARRAY2" => ["op_array"],
    "ARYCAT" => ["op_array", "op_arycat"],
    "STRING" => ["op_string"],
    "STRCAT" => ["op_string"],
    "HASH" => ["op_hash"],
    "HASHADD" => ["op_hash", "op_hashadd"],
    "HASHCAT" => ["op_hash", "op_hashcat"],
    "LAMBDA" => ["op_lambda", "op_closure"],
    "BLOCK" => ["op_block_make", "op_closure"],
    "METHOD" => ["op_method"],
    "UNDEF" => ["op_undef", "op_alias", "op_object", "op_reflect", "op_message", "op_exception", "op_string", "op_blkpush", "op_closure"],
    "ALIAS" => ["op_alias", "op_object", "op_reflect", "op_exception_details", "op_exception_backtrace", "op_exception", "op_message", "op_string", "op_closure", "op_blkpush"],
    "OCLASS" => ["op_oclass", "op_object"],
    "CLASS" => ["op_class", "op_object", "op_mixin"],
    "MODULE" => ["op_module", "op_object", "op_mixin"],
    "EXEC" => ["op_exec"],
    "DEF" => ["op_def"],
    "SCLASS" => ["op_sclass", "op_object"],
    "TCLASS" => ["op_tclass"],
    "STOP" => ["op_stop"],
    "GETIDX0" => ["op_getidx", "op_rite40"],
    "SSEND0" => ["op_send", "op_rite40"],
    "SEND0" => ["op_send", "op_rite40"],
    "RETSELF" => ["op_return", "op_rite40"],
    "RETNIL" => ["op_return", "op_rite40"],
    "RETTRUE" => ["op_return", "op_rite40"],
    "RETFALSE" => ["op_return", "op_rite40"],
    "ADDILV" => ["op_arith_imm", "op_rite40"],
    "SUBILV" => ["op_arith_imm", "op_rite40"],
    "TDEF" => ["op_def", "op_object", "op_rite40"],
    "SDEF" => ["op_def", "op_sclass", "op_object", "op_rite40"],
    "JMPUW" => ["op_jmpuw", "op_exception"],
    "MATCHERR" => ["op_exception", "op_rite40", "op_message", "op_string", "op_blkpush", "op_closure"],
    "BLKCALL" => ["op_closure", "op_rite40"]
  }.freeze
end
