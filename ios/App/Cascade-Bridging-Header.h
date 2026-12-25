#include <stdbool.h>
typedef struct MobileTerminal MobileTerminal;
char *cascade_mobile_request(const char *request);
void cascade_mobile_free(char *response);
MobileTerminal *cascade_terminal_open(const char *request);
char *cascade_terminal_next(MobileTerminal *terminal);
bool cascade_terminal_write(MobileTerminal *terminal, const char *data, bool line);
void cascade_terminal_close(MobileTerminal *terminal);
