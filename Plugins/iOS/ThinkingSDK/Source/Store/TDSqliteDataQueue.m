#import "TDSqliteDataQueue.h"
#import <sqlite3.h>

#import "TDLogging.h"
#if __has_include(<ThinkingDataCore/TDJSONUtil.h>)
#import <ThinkingDataCore/TDJSONUtil.h>
#else
#import "TDJSONUtil.h"
#endif
#import "TDConfig.h"
#import "TDEventRecord.h"

@implementation TDSqliteDataQueue {
    sqlite3 *_database;
    NSInteger _allmessageCount;
    NSRecursiveLock *_dbLock;
    // Filtered counts are accessed only while _dbLock is held. Total counts query SQLite directly.
    NSMutableDictionary<NSString *, NSNumber *> *_appidCountCache;
}

- (void) closeDatabase {
    sqlite3_close(_database);
}

- (void) dealloc {
    [self closeDatabase];
}

+ (TDSqliteDataQueue *)sharedInstanceWithAppid:(NSString *)appid {
    static TDSqliteDataQueue *sharedInstance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *filepath = [[NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES) lastObject] stringByAppendingPathComponent:@"TDData-data.plist"];
        sharedInstance = [[self alloc] initWithPath:filepath withAppid:appid];
    });
    return sharedInstance;
}

- (id)initWithPath:(NSString *)filePath withAppid:(NSString *)appid {
    self = [super init];
    _dbLock = [[NSRecursiveLock alloc] init];
    _dbLock.name = @"com.thinkingdata.sqlite.lock";
    _appidCountCache = [[NSMutableDictionary alloc] init];
    if (sqlite3_initialize() != SQLITE_OK) {
        return nil;
    }
    if (sqlite3_open_v2([filePath UTF8String], &_database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, NULL) == SQLITE_OK ) {
        [self enableWALMode];
        NSString *_sql = @"create table if not exists TDData (id INTEGER PRIMARY KEY AUTOINCREMENT, content TEXT, appid TEXT, creatAt INTEGER)";
        char *errorMsg;
        if (sqlite3_exec(_database, [_sql UTF8String], NULL, NULL, &errorMsg)==SQLITE_OK) {
        } else {
            return nil;
        }
        
        _allmessageCount = [self sqliteCount];
        
        if (![self isExistColumnInTable:@"appid"] || ![self isExistColumnInTable:@"creatAt"]) {
            [self addColumn:appid];
        } else if (_allmessageCount > 0) {
            [self delExpiredData];
        }
        
        if (![self isExistColumnInTable:@"uuid"]) {
            [self addColumnText:@"uuid"];
        }

        // Build the index after legacy column migration, off the initialization thread.
        __weak __typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            [weakSelf createIndexIfNeeded];
        });
        
    } else {
        return nil;
    }
    return self;
}

- (void)enableWALMode {
    sqlite3_stmt *statement = NULL;
    int rc = sqlite3_prepare_v2(_database, "PRAGMA journal_mode=WAL;", -1, &statement, NULL);
    const char *journalMode = NULL;
    if (rc == SQLITE_OK) {
        rc = sqlite3_step(statement);
        if (rc == SQLITE_ROW) {
            journalMode = (const char *)sqlite3_column_text(statement, 0);
        }
    }
    BOOL enabled = journalMode && sqlite3_stricmp(journalMode, "wal") == 0;
    if (!enabled) {
        TDLogError(@"Enable WAL failed. Journal mode: %s, SQLite code: %d, error: %s",
                   journalMode ?: "unknown", rc, sqlite3_errmsg(_database));
    }
    sqlite3_finalize(statement);
    if (enabled) {
        // WAL + NORMAL reduces per-transaction syncs; recent commits can be lost on power failure.
        [self execUpdateSQL:@"PRAGMA synchronous=NORMAL;"];
    }
}

- (void)createIndexIfNeeded {
    [self execUpdateSQL:@"CREATE INDEX IF NOT EXISTS idx_TDData_appid_id ON TDData(appid, id);"];
}

- (void)addColumn:(NSString *)appid {
    [_dbLock lock];
    int epochInterval = [[NSDate date] timeIntervalSince1970];
    NSString *query;
    if (appid.length > 0 && [appid isKindOfClass: [NSString class]])
        query = [NSString stringWithFormat:@"alter table TDData add 'appid' TEXT default \"%@\"", appid];
    else
        query = [NSString stringWithFormat:@"alter table TDData add 'appid' TEXT"];
    NSString *query2 = [NSString stringWithFormat:@"alter table TDData add 'creatAt' INTEGER default %d ", epochInterval];
    char *errMsg;
    @try {
        sqlite3_exec(_database, [query UTF8String], NULL, NULL, &errMsg);
        sqlite3_exec(_database, [query2 UTF8String], NULL, NULL, &errMsg);
    } @catch (NSException *exception) {
        TDLogError(@"addColumn: %@", exception);
    }
    [_dbLock unlock];
}

- (void)addColumnText:(NSString *)columnText {
    [_dbLock lock];
    NSString *query = [NSString stringWithFormat:@"alter table TDData add '%@' TEXT", columnText];;
    char *errMsg;
    @try {
        sqlite3_exec(_database, [query UTF8String], NULL, NULL, &errMsg);
    } @catch (NSException *exception) {
        TDLogError(@"addColumn: %@", exception);
    }
    [_dbLock unlock];
}

- (BOOL)isExistColumnInTable:(NSString *)column {
    [_dbLock lock];
    sqlite3_stmt *statement = nil;
    NSString *sql = [NSString stringWithFormat:@"PRAGMA table_info(TDData)"];
    if (sqlite3_prepare_v2(_database, [sql UTF8String], -1, &statement, NULL) != SQLITE_OK ) {
        sqlite3_finalize(statement);
        [_dbLock unlock];
        return NO;
    }
    while (sqlite3_step(statement) == SQLITE_ROW) {
        NSString *columntem = [[NSString alloc] initWithCString:(char *)sqlite3_column_text(statement, 1) encoding:NSUTF8StringEncoding];
        
        if ([column isEqualToString:columntem]) {
            sqlite3_finalize(statement);
            [_dbLock unlock];
            return YES;
        }
    }
    sqlite3_finalize(statement);
    [_dbLock unlock];
    return NO;
}

- (void)delExpiredData {
    NSTimeInterval oneDay = 24*60*60*1;
    
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    NSDate *date = [[NSDate alloc] initWithTimeIntervalSinceNow: -oneDay * [TDConfig expirationDays]];
#pragma clang diagnostic pop

    int expirationDate = [date timeIntervalSince1970];
    [self removeOldRecords:expirationDate];
}

- (NSInteger)addObject:(id)obj withAppid:(NSString *)appid {
    [_dbLock lock];
    
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    NSUInteger maxCacheSize = [TDConfig maxNumEvents];
#pragma clang diagnostic pop

    if (_allmessageCount >= maxCacheSize) {
        [self removeFirstRecords:100 withAppid:nil];
    }
    
    NSString *jsonStr = [TDJSONUtil JSONStringForObject:obj];
    if (!jsonStr) {
        NSInteger count = [self sqliteCountForAppid:appid];
        [_dbLock unlock];
        return count;
    }
    NSTimeInterval epochInterval = [[NSDate date] timeIntervalSince1970];
    NSString *query = @"INSERT INTO TDData(content, appid, creatAt) values(?, ?, ?)";
    sqlite3_stmt *insertStatement = NULL;
    int rc;
    rc = sqlite3_prepare_v2(_database, [query UTF8String],-1, &insertStatement, nil);
    if (rc == SQLITE_OK) {
        sqlite3_bind_text(insertStatement, 1, [jsonStr UTF8String], -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(insertStatement, 2, [appid UTF8String], -1, SQLITE_TRANSIENT);
        sqlite3_bind_int(insertStatement, 3, epochInterval);
        
        rc = sqlite3_step(insertStatement);
        if (rc == SQLITE_DONE) {
            _allmessageCount ++;
            NSNumber *cached = appid ? _appidCountCache[appid] : nil;
            if (cached) {
                _appidCountCache[appid] = @(cached.integerValue + 1);
            }
        }
    }
    
    sqlite3_finalize(insertStatement);
    NSInteger count = [self sqliteCountForAppid:appid];
    [_dbLock unlock];
    return count;
}

- (NSArray<TDEventRecord *> *)getFirstRecords:(NSUInteger)recordSize withAppid:(NSString *)appid {
    [_dbLock lock];
    if (_allmessageCount == 0) {
        [_dbLock unlock];
        return @[];
    }
    
    NSMutableArray *records = [[NSMutableArray alloc] init];
    NSString *query = @"SELECT id,content FROM TDData where appid=? ORDER BY id ASC LIMIT ?";
    sqlite3_stmt *stmt = NULL;
    int rc = sqlite3_prepare_v2(_database, [query UTF8String], -1, &stmt, NULL);
    if (rc == SQLITE_OK) {
        sqlite3_bind_text(stmt, 1, [appid UTF8String], -1, SQLITE_TRANSIENT);
        sqlite3_bind_int(stmt, 2, (int)recordSize);
        while (sqlite3_step(stmt) == SQLITE_ROW) {
            sqlite3_int64 index = sqlite3_column_int64(stmt, 0);
            char *jsonChar = (char *)sqlite3_column_text(stmt, 1);
            if (!jsonChar) {
                continue;
            }
            
            @try {
                NSData *jsonData = [[NSString stringWithUTF8String:jsonChar] dataUsingEncoding:NSUTF8StringEncoding];
                NSError *err;
                if (jsonData) {
                    NSDictionary *eventDict = [NSJSONSerialization JSONObjectWithData:jsonData
                                                                              options:NSJSONReadingMutableContainers
                                                                                error:&err];
                    if (!err && [eventDict isKindOfClass:[NSDictionary class]]) {
                        [records addObject:[[TDEventRecord alloc] initWithIndex:[NSNumber numberWithLongLong:index] content:eventDict]];
                    }
                }
            } @catch (NSException *exception) {
                
            }
        }
    }
    sqlite3_finalize(stmt);
    [_dbLock unlock];
    return records;
}

- (BOOL)removeDataWithuids:(NSArray *)uids {
    if (uids.count == 0) {
        return NO;
    }
    
    [_dbLock lock];
    NSString *query = [NSString stringWithFormat:@"DELETE FROM TDData WHERE uuid IN (%@);", [uids componentsJoinedByString:@","]];
    sqlite3_stmt *stmt = NULL;

    if (sqlite3_prepare_v2(_database, query.UTF8String, -1, &stmt, NULL) != SQLITE_OK) {
        TDLogError(@"Delete records Error: %s", sqlite3_errmsg(_database));
        [_dbLock unlock];
        return NO;
    }
    if (sqlite3_step(stmt) != SQLITE_DONE) {
        TDLogError(@"Delete records Error: %s", sqlite3_errmsg(_database));
        sqlite3_finalize(stmt);
        [_appidCountCache removeAllObjects];
        _allmessageCount = [self sqliteCount];
        [_dbLock unlock];
        return NO;
    }
    sqlite3_finalize(stmt);
    [_appidCountCache removeAllObjects];
    _allmessageCount = [self sqliteCount];
    [_dbLock unlock];
    return YES;
}

- (BOOL)removeFirstRecords:(NSUInteger)recordSize withAppid:(NSString *)appid {
    [_dbLock lock];
    NSString *query;
    
    if (appid.length == 0) {
        query = @"DELETE FROM TDData WHERE id IN (SELECT id FROM TDData ORDER BY id ASC LIMIT ?)";
    } else {
        query = @"DELETE FROM TDData WHERE id IN (SELECT id FROM TDData where appid=? ORDER BY id ASC LIMIT ?)";
    }
    
    sqlite3_stmt *stmt = NULL;
    int rc = sqlite3_prepare_v2(_database, [query UTF8String], -1, &stmt, NULL);
    
    if (rc == SQLITE_OK) {
        if (appid.length == 0) {
            sqlite3_bind_int(stmt, 1, (int)recordSize);
        } else {
            sqlite3_bind_text(stmt, 1, [appid UTF8String], -1, SQLITE_TRANSIENT);
            sqlite3_bind_int(stmt, 2, (int)recordSize);
        }
        rc = sqlite3_step(stmt);
        if (rc != SQLITE_DONE && rc != SQLITE_OK) {
            sqlite3_finalize(stmt);
            [_appidCountCache removeAllObjects];
            _allmessageCount = [self sqliteCount];
            [_dbLock unlock];
            return NO;
        }
    } else {
        sqlite3_finalize(stmt);
        [_dbLock unlock];
        return NO;
    }
    sqlite3_finalize(stmt);
    [_appidCountCache removeAllObjects];
    _allmessageCount = [self sqliteCount];
    [_dbLock unlock];
    return YES;
}

- (NSArray *)upadteRecordIds:(NSArray<NSNumber *> *)recordIds {
    if (recordIds.count == 0) {
        return @[];
    }
    [_dbLock lock];
    if (![self execUpdateSQL:@"BEGIN IMMEDIATE TRANSACTION;"]) {
        [_dbLock unlock];
        return @[];
    }

    NSMutableArray *uids = [NSMutableArray arrayWithCapacity:recordIds.count];
    BOOL success = YES;
    for (NSNumber *recordId in recordIds) {
        NSString *uuid = [self rand13NumString];
        NSString *query = [NSString stringWithFormat:@"UPDATE TDData SET uuid = '%@' WHERE id = %lld;", uuid, [recordId longLongValue]];
        if (![self execUpdateSQL:query]) {
            success = NO;
            break;
        }
        [uids addObject:uuid];
    }
    if (success) {
        success = [self execUpdateSQL:@"COMMIT;"];
    }
    if (!success) {
        // Some SQLite errors already roll back the transaction automatically.
        if (!sqlite3_get_autocommit(_database)) {
            [self execUpdateSQL:@"ROLLBACK;"];
        }
        [uids removeAllObjects];
    }
    [_dbLock unlock];
    return uids;
}



-(NSString *)rand13NumString
{
    int NUMBER_OF_CHARS = 13;
    
    char data[NUMBER_OF_CHARS];
    
    for (int x = 0; x < NUMBER_OF_CHARS; data[x++] = (char)('1' + (arc4random_uniform(9))));
    
    NSString *numString = [[NSString alloc] initWithBytes:data length:NUMBER_OF_CHARS encoding:NSUTF8StringEncoding];
    
    return numString;
}


- (BOOL)execUpdateSQL:(NSString *)sql {
    [_dbLock lock];
    sqlite3_stmt *stmt = NULL;
    if (sqlite3_prepare_v2(_database, sql.UTF8String, -1, &stmt, NULL) != SQLITE_OK) {
        TDLogError(@"Update Records Error: %s", sqlite3_errmsg(_database));
        sqlite3_finalize(stmt);
        [_dbLock unlock];
        return NO;
    }
    if (sqlite3_step(stmt) != SQLITE_DONE) {
        TDLogError(@"Update Records Error: %s", sqlite3_errmsg(_database));
        sqlite3_finalize(stmt);
        [_dbLock unlock];
        return NO;
    }
    sqlite3_finalize(stmt);
    [_dbLock unlock];
    return YES;
}

- (BOOL)removeOldRecords:(int)timestamp {
    [_dbLock lock];
    NSString *query = @"DELETE FROM TDData WHERE creatAt<?";
    
    sqlite3_stmt *stmt = NULL;
    int rc = sqlite3_prepare_v2(_database, [query UTF8String], -1, &stmt, NULL);
    if (rc == SQLITE_OK) {
        sqlite3_bind_int(stmt, 1, (int)timestamp);
        sqlite3_step(stmt);
    }
    sqlite3_finalize(stmt);
    [_appidCountCache removeAllObjects];
    _allmessageCount = [self sqliteCount];
    [_dbLock unlock];
    return YES;
}

- (NSInteger)sqliteCount {
    return [self sqliteCountForAppid:nil];
}

- (NSInteger)sqliteCountForAppid:(NSString *)appid {
    [_dbLock lock];
    NSNumber *cached = appid ? _appidCountCache[appid] : nil;
    if (cached) {
        [_dbLock unlock];
        return cached.integerValue;
    }
    NSString *query;
    NSInteger count = 0;
    if (appid == nil) {
        query = @"select count(*) from TDData";
    } else {
        query = @"select count(*) from TDData where appid=? ";
    }
    
    sqlite3_stmt *stmt = NULL;
    int rc = sqlite3_prepare_v2(_database, [query UTF8String], -1, &stmt, NULL);
    
    if (rc == SQLITE_OK) {
        if (appid != nil) {
            sqlite3_bind_text(stmt, 1, [appid UTF8String], -1, SQLITE_TRANSIENT);
        }
        if (sqlite3_step(stmt) == SQLITE_ROW) {
            count = sqlite3_column_int(stmt, 0);
            if (appid != nil) {
                _appidCountCache[appid] = @(count);
            }
        }
    }
    
    sqlite3_finalize(stmt);
    [_dbLock unlock];
    return count;
}

- (void)deleteAll:(NSString *)appid {
    if ([appid isKindOfClass:[NSString class]] && appid.length > 0) {
        [_dbLock lock];
        NSString *query = @"DELETE FROM TDData where appid=? ";
        
        sqlite3_stmt *stmt = NULL;
        int rc = sqlite3_prepare_v2(_database, [query UTF8String], -1, &stmt, NULL);
        if (rc == SQLITE_OK) {
            sqlite3_bind_text(stmt, 1, [appid UTF8String], -1, SQLITE_TRANSIENT);
            sqlite3_step(stmt);
        }
        sqlite3_finalize(stmt);
        
        [_appidCountCache removeAllObjects];
        _allmessageCount = [self sqliteCount];
        [_dbLock unlock];
    }
}

@end
