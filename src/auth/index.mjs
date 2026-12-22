import { DynamoDBClient, GetItemCommand } from "@aws-sdk/client-dynamodb";
import { normalizeEmail, subscription } from "../common/subscription.mjs";

const db = new DynamoDBClient({});

export async function handler(event) {
  const attrs = event.request?.userAttributes;
  if (event.triggerSource === "PreSignUp_SignUp") {
    if (event.userName?.toLowerCase() === "cicd-test-user") throw new Error("Username is reserved.");
    const email = normalizeEmail(attrs.email);
    const { Item } = await db.send(new GetItemCommand({
      TableName: process.env.WHITELIST_TABLE,
      Key: { email: { S: email } },
      ConsistentRead: true,
    }));
    if (Item?.enabled?.BOOL !== true) throw new Error("Email is not allowed to sign up.");
  }

  if (event.triggerSource === "PostConfirmation_ConfirmSignUp" && attrs.email_verified === "true") {
    try {
      await subscription(attrs.email, true);
    } catch (error) {
      // Account confirmation already succeeded. Allow retry from the dashboard.
      console.error("Subscription request failed", error.name);
    }
  }
  return event;
}
