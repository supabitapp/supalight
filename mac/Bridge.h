#pragma once
#include <stdbool.h>
#include "core.h"

bool sl_install_move(void);
void sl_install_offer_links(void);
bool sl_updates_start(void);
void sl_updates_check(void);
bool sl_updates_automatic(void);
void sl_updates_set_automatic(bool on);
