//
//  ALTAppleAPISession.m
//  AltSign
//
//  Created by Riley Testut on 11/15/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

#import "ALTAppleAPISession.h"
#import "ALTAccount.h"
#import "ALTAnisetteData.h"

@implementation ALTAppleAPISession

- (instancetype)initWithDSID:(id)dsid authToken:(NSString *)authToken anisetteData:(ALTAnisetteData *)anisetteData
{
    self = [super init];
    if (self)
    {
        if ([dsid isKindOfClass:[NSNumber class]]) {
            _dsid = [(NSNumber *)dsid stringValue];
        } else if ([dsid isKindOfClass:[NSString class]]) {
            _dsid = [dsid copy];
        } else if (dsid != nil) {
            _dsid = [NSString stringWithFormat:@"%@", dsid];
        } else {
            _dsid = @"";
        }
        _authToken = [authToken copy] ?: @"";
        _anisetteData = [anisetteData copy];
    }
    
    return self;
}

#pragma mark - NSObject -

- (NSString *)description
{
    return [NSString stringWithFormat:@"<%@: %p, DSID: %@, Auth Token: %@, Anisette Data: %@>", NSStringFromClass([self class]), self, self.dsid, self.authToken, self.anisetteData];
}

@end
