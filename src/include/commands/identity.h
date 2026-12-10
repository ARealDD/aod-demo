/*-------------------------------------------------------------------------
 *
 * identity.h
 *	  Trusted issuers and the identity tokens carried by a connection.
 *
 * src/include/commands/identity.h
 *
 *-------------------------------------------------------------------------
 */
#ifndef IDENTITY_H
#define IDENTITY_H

#include "nodes/nodes.h"

/* src/backend/commands/identity.c */
extern void set_identity_tokens(const char *access_token,
								const char *end_user_token);
extern void set_transaction_identity_token(const char *end_user_token);
extern void identity_discard_all(void);
extern void identity_statement_start(void);
extern void identity_transaction_statement(bool allowed_after_failure);
extern void identity_client_transaction_start(void);
extern void identity_transaction_end(void);

extern bool identity_context_active(void);
extern void identity_check_utility(Node *parsetree);
extern void identity_check_outbound_connection(void);
extern void identity_set_parallel_context(bool active);
extern List *get_identity_role_oids(void);
extern const char *identity_content_id(void);

#endif							/* IDENTITY_H */
