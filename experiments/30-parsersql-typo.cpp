// ParserSQL 1.2.0 with nothing around it: print the status and the type of one statement. Experiment 30 compiles this.
#include <cstdio>
#include <cstring>

#include "sql_parser/parser.h"

using namespace sql_parser;

int main(int argc, char** argv) {
    if (argc != 2) return 2;
    Parser<Dialect::MySQL> parser;
    const ParseResult result = parser.parse(argv[1], std::strlen(argv[1]));
    const char* status = result.status == ParseResult::OK ? "OK" : result.status == ParseResult::PARTIAL ? "PARTIAL" : "ERROR";
    const char* type = result.stmt_type == StmtType::UNKNOWN ? "UNKNOWN" : result.stmt_type == StmtType::SELECT ? "SELECT" : "another";
    std::printf("status=%s type=%s\n", status, type);
}
