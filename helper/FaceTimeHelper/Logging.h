//
//  Logging.h
//  FaceTimeHelper
//
//  Created by Samer Shihabi on 11/29/20.
//  Copyright © 2026 OpenClaw FaceTime contributors. All rights reserved.
//  Adapted and modified from the Apache-2.0 BlueBubbles helper.
//  See THIRD_PARTY_NOTICES.md.
//
#ifndef Logging_h
#define Logging_h

#ifdef DEBUG
#    include <os/log.h>
#    define DLog(N, ...) os_log_with_type(os_log_create("com.openclaw.facetime", "DEBUG"),OS_LOG_TYPE_DEFAULT,N ,##__VA_ARGS__)
#else
#    define DLog(...) /* */
#endif

#endif /* Logging_h */
