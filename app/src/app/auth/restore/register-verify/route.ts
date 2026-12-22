import type { NextRequest } from 'next/server';
import { handleRegisterVerify } from '@/lib/restoreCredentials';

export const dynamic = 'force-dynamic';

export async function POST(request: NextRequest) {
  return handleRegisterVerify(request);
}
