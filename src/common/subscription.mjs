import { createHash } from "node:crypto";
import { CognitoIdentityProviderClient, GetUserCommand } from "@aws-sdk/client-cognito-identity-provider";
import {
  SNSClient, SubscribeCommand, GetSubscriptionAttributesCommand, paginateListSubscriptionsByTopic,
} from "@aws-sdk/client-sns";

const cognito = new CognitoIdentityProviderClient({});
const sns = new SNSClient({});
const TopicArn = process.env.SNS_TOPIC_ARN;

export function normalizeEmail(email) {
  const value = email?.trim().toLowerCase();
  if (!value || !/^[^@\s]+@[^@\s]+$/.test(value)) throw new Error("Invalid email");
  return value;
}

function keyFor(email) {
  return createHash("sha256").update(normalizeEmail(email)).digest("hex");
}

export async function identity(event) {
  const context = event.requestContext;
  const claims = context?.authorizer?.jwt?.claims;
  const userId = claims?.sub;
  const token = (event.headers?.authorization ?? event.headers?.Authorization)?.match(/^Bearer (.+)$/i)?.[1];
  const denied = () => Object.assign(new Error("Verified account required"), { statusCode: 401 });
  if (!token || !userId || claims.token_use !== "access") throw denied();
  let profile;
  try {
    profile = await cognito.send(new GetUserCommand({ AccessToken: token }));
  } catch (error) {
    if (error.name === "NotAuthorizedException" || error.name === "UserNotFoundException") throw denied();
    throw error;
  }
  const attrs = Object.fromEntries(profile.UserAttributes.map(({ Name, Value }) => [Name, Value]));
  if (attrs.sub !== userId || attrs.email_verified !== "true") throw denied();
  const email = normalizeEmail(attrs.email);
  return { userId, email, recipientKey: keyFor(email) };
}

async function subscribers() {
  const rows = [];
  for await (const page of paginateListSubscriptionsByTopic({ client: sns }, { TopicArn })) {
    rows.push(...(page.Subscriptions ?? []));
  }
  return rows;
}

function confirmed(row) {
  return row.SubscriptionArn?.startsWith("arn:");
}

// Fail closed if any confirmed endpoint could receive another user's reminder.
async function verifyFilter(row) {
  if (row.Protocol !== "email") throw new Error("Unexpected SNS protocol");
  const { Attributes } = await sns.send(new GetSubscriptionAttributesCommand({
    SubscriptionArn: row.SubscriptionArn,
  }));
  const filter = JSON.parse(Attributes?.FilterPolicy ?? "{}");
  const keys = filter.recipientKey;
  if ((Attributes.FilterPolicyScope ?? "MessageAttributes") !== "MessageAttributes" ||
      Object.keys(filter).length !== 1 || !Array.isArray(keys) ||
      keys.length !== 1 || keys[0] !== keyFor(row.Endpoint)) {
    throw new Error("Unsafe SNS subscription filter");
  }
}

export async function isSubscribed(recipientKey) {
  if (!recipientKey) throw new Error("Missing recipient key");
  const active = (await subscribers()).filter(confirmed);
  await Promise.all(active.map(verifyFilter));
  return active.filter(row => keyFor(row.Endpoint) === recipientKey).length === 1;
}

export async function subscription(address, request = false, resend = false) {
  const email = normalizeEmail(address);
  const matches = (await subscribers()).filter(row =>
    row.Protocol === "email" && normalizeEmail(row.Endpoint) === email);
  const active = matches.filter(confirmed);
  if (active.length > 1) throw new Error("Duplicate SNS subscriptions");
  if (active.length) {
    await verifyFilter(active[0]);
    return { email, status: "SUBSCRIBED" };
  }
  if (request && (!matches.length || resend)) {
    await sns.send(new SubscribeCommand({
      TopicArn, Protocol: "email", Endpoint: email,
      Attributes: { FilterPolicy: JSON.stringify({ recipientKey: [keyFor(email)] }) },
    }));
    return { email, status: "PENDING_CONFIRMATION" };
  }
  return { email, status: matches.length ? "PENDING_CONFIRMATION" : "NOT_SUBSCRIBED" };
}
